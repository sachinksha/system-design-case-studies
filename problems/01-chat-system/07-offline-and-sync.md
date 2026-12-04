# 07 — Offline Behavior, Sync, and Catch-Up

Covers FR-O1 to FR-O5. This is where the design is tested the hardest: a device may be offline for minutes, hours, or days, and messages may arrive in the background while the app is closed.

## 1. Offline states

A device is in one of these states. The UI and the sync engine treat them differently.

| State | Example | Reads | Writes | Live frames |
|-------|---------|-------|--------|-------------|
| Online and live | Tab open, socket up | Network, cached | Sent immediately | Yes |
| Connecting | Socket opening after wake | Cached | Queued | No |
| Degraded | Socket up, high latency or dropping | Network with retries | Queued on timeout | Intermittent |
| Offline | No network | Cached only | Queued | No |
| Backgrounded | Mobile app suspended, or web tab hidden | Cached | Queued until resumed | No (push notifications instead) |
| Stale | Offline longer than the sync window (7 days) | Cached, marked stale | Queued | Resync required |

## 2. What is stored on the device

| Store | Contents | Retention | Limit |
|-------|----------|-----------|-------|
| `inbox` (IndexedDB) | Inbox rows for all conversations the device has seen | Until removed from inbox or logout | About 5,000 rows |
| `conversations` | Metadata (title, members snapshot, type) | Same as inbox | About 5,000 rows |
| `messages` | Messages keyed by `(conversation_id, seq)` with `message_id` index | Last 500 messages per conversation, plus any open-thread window | Storage quota; eviction is by least recent open |
| `outbox` | Pending sends: `client_msg_id`, `conversation_id`, body, `created_at`, attempt count | Until acked or 72 hours | Unbounded in principle, capped at 1,000 per device |
| `cursors` | Per device: `user_seq` (sync cursor), per conversation: `watermark`, `last_read_sent`, `last_delivered_sent` | Same as messages | Small |
| `meta` | Schema version, device ID, last successful sync time | Permanent | Small |

Writes to `messages`, `outbox`, and `cursors` for the same change happen in one IndexedDB transaction. A crash never leaves a message without its cursor or the reverse.

### 2.1 Storage pressure

Browsers can evict storage under pressure. The client:

- Requests persistent storage (`navigator.storage.persist()`) when the user has a few conversations.
- Treats a missing or corrupt store as a cold start (§8).
- Never treats the outbox as evictable. If the store is evicted, the outbox is lost. The UI warns the user if pending messages exist and persistence is not granted.

## 3. The reconnect protocol

On every socket connection, the client sends a `hello` frame with its cursor (see [10](10-api-design.md) §4.3):

```json
{
  "t": "hello",
  "device_id": "5f1c...",
  "user_seq": 88412,
  "app_version": "1.14.2"
}
```

The server responds with `hello_ok`, which contains the current server time, the highest `user_seq` it knows for this user, and a `resync` flag if the cursor is too old.

```mermaid
sequenceDiagram
  participant C as Client
  participant GW as Gateway
  participant SY as Sync service
  participant SC as ScyllaDB

  C->>GW: hello (device_id, user_seq = 88412)
  GW->>GW: authenticate, register device in session registry
  GW-->>C: hello_ok (server_user_seq = 88470, resync = false)
  C->>SY: GET /v1/sync?cursor=88412 (with lookback of 50)
  SY->>SC: SELECT user_events WHERE user_id = ? AND user_seq > 88362
  SC-->>SY: events 88363..88470
  SY-->>C: events, next_cursor = 88470
  C->>C: derive conversations needing message fill
  C->>SY: GET /v1/conversations/{id}/messages?after_seq=...
  SY-->>C: messages
  C->>C: merge into timelines, advance watermarks, persist cursor
  C->>GW: live frames resume
```

The client sends the `sync` request before it treats live frames as authoritative. Live frames that arrive during sync are inserted by `seq`, so the order of these steps does not affect correctness.

## 4. Outbox: sending while offline

### 4.1 Rules

1. **One in flight per conversation.** The outbox sends the head message for a conversation and waits for its ack before sending the next one. This makes the order the user typed the order the server commits, for a single device.
2. **Conversations are independent.** A stuck conversation does not block the others.
3. **Retries use the same `client_msg_id`.** Idempotency is guaranteed by the server (see [06](06-ordering-and-consistency.md) §6).
4. **Backoff.** After a failed attempt, the wait is `min(60 s, 1 s × 2^attempt)` with full jitter. Attempts reset on successful ack.
5. **Expiry.** An outbox entry older than 72 hours is marked `failed`. The user can retry, which creates a new `client_msg_id`.
6. **Ordering across reconnect.** On reconnect, the outbox resumes the head message of each conversation. Messages created offline keep their local order.

### 4.2 Why one in flight

Pipelining (sending several messages without waiting) would be faster but could reorder: if the first message fails and is retried after the second is committed, the server order would not match what the user typed. The cost of one in flight is one round trip per message. That is acceptable for chat, where a typing human cannot produce messages faster than that anyway. Pipelining with a per-conversation client sequence and server-side check is an option recorded in [15](15-extensions-and-roadmap.md).

### 4.3 Example

```text
Offline at 10:00. User types three messages: "a", "b", "c".
  outbox(C) = [a(pending), b(pending), c(pending)]
  Timeline shows all three with clock icons.

Connection restored at 10:05. Meanwhile another member posted seq 1201 and 1202.
  send a -> committed at seq 1200 (before the other member's messages reached the owner's sequence).
  send b -> committed at seq 1203.
  send c -> committed at seq 1204.

Sorted timeline on every device:
  1200 a (sent by this device)
  1201 (other member)
  1202 (other member)
  1203 b
  1204 c
```

The order on the wire is the order the owner committed the messages, and every device agrees on it. Each of this device's messages keeps its relative order, because the outbox sends them one at a time. What the user does not get is a guarantee that their offline messages appear above messages that were committed while they were offline. Those messages are committed at the time they are sent, so the server order is the correct one.

## 5. Delivery while offline

### 5.1 What happens on the server

While the device is offline, fan-out has already written a `user_event` for each committed message in a small conversation, and it has updated the inbox and state. Nothing is lost on the server.

For large conversations, there is no per-member event. The device relies on the sync procedure in §6.3.

### 5.2 Push notifications

Offline users (no live device in the registry) receive a push notification through the push service. The notification contains the sender name and a short preview, respecting per-conversation mute. Tapping it opens the app, which runs the reconnect protocol. The notification is a hint, not the source of truth: a notification that is not delivered does not lose a message.

## 6. Sync procedure

### 6.1 The sync endpoint

```http
GET /v1/sync?cursor=88362&limit=500
```

The server returns events with `user_seq > cursor`, in order, up to `limit`, with `next_cursor` and `has_more`. The client starts the request 50 events before its stored cursor (the **lookback**), which covers the window where a lower `user_seq` was assigned but not yet committed. Events are deduplicated by `(conversation_id, seq)` or `(conversation_id, version)`.

Why the lookback: `user_seq` is allocated before the event row is written, so a reader can see `user_seq = N+1` while `N` is still being written. The lookback catches `N` on the next sync. This is a bounded window, not an assumption that writes are instant.

### 6.2 Event types

| Type | Meaning | Client action |
|------|---------|---------------|
| `message` | A message exists in a conversation, up to `seq_hint` | Fill messages for that conversation after its watermark |
| `membership` | Membership changed (`version_hint`) | Refresh conversation metadata and member list. Remove the conversation if the device's user was removed. |
| `conversation` | Title, avatar, or settings changed | Refresh metadata |
| `receipt` | Another device changed a read cursor | Update read state. Nothing to fetch. |

Events are coalesced on the client. Many `message` events for the same conversation become one fill, after the highest hint.

### 6.3 Large conversations

Large conversations do not produce per-member events. On reconnect the client runs the **large-group check**:

```text
for each conversation in the inbox where type = group and member_count > 256:
    if conversation.last_seq_hint > local watermark: fill
```

The check reads the inbox state, which the throttled job keeps close to current (see [04](04-conversation-listing.md) §8). It is bounded by the number of large groups the user is in, which is small in practice.

### 6.4 Resync when the cursor is too old

If the cursor is older than the retention window (7 days), the sync endpoint returns `410 Gone` with `{"type": "resync_required"}`. The client runs a **full resync**:

```text
1. Fetch the inbox from the top (all pages, bounded by a sanity limit), replacing local inbox rows by state_version.
2. For each of the top 100 conversations by sort_ts: fetch the latest 50 messages. Replace the local timeline window.
3. For older conversations: keep the metadata, drop the message cache beyond the latest 50 (fetched on open).
4. Set the user_seq cursor to the value returned by the inbox fetch's server_user_seq.
5. Mark the sync complete. Resume live frames.
```

Pending outbox entries are kept during resync and sent after it completes.

The full resync is the only time a client may discard local messages. Outside of it, local messages are never deleted except by the storage eviction policy.

## 7. Multi-device

Each device has its own `device_id`, its own socket, and its own cursors.

- **Read state is per user**, not per device. A read on the phone moves the read cursor for the user, and the laptop receives a `receipt` event and clears its badge.
- **Delivery is per device**. A message is delivered to the user if any device receives it. Delivered receipts for the sender reflect the user, not each device.
- **Outbox is per device**. A message sent from the laptop is not in the phone's outbox.
- **Echo.** A message sent from one device appears on the others through the normal receive path. The originating device skips its own echo because it already has the message.

## 8. Cold start with an empty cache

First login, or a cleared cache:

1. Fetch the inbox first page. Render it.
2. Open the socket with `hello` and `user_seq = 0` (no cursor). The server responds with `resync = true`, which runs the full resync from §6.4 as a background task.
3. The thread for the open conversation is loaded directly from history: the latest 50 messages.
4. Lazy loading covers the rest.

## 9. Scenarios

### 9.1 Phone closed for three days

- During three days, fan-out writes about 300 user events and updates for the user's conversations.
- The user opens the app. The client reads its cache (three-day-old inbox), shows it, and reconnects.
- The socket sends `hello` with the old cursor. The sync endpoint returns all events in the window, in pages of 500.
- The client fills the conversations with new messages. The inbox reorders by `sort_ts`.
- Within a few seconds the app is current.

### 9.2 Phone offline for 10 days

- The cursor is older than the 7-day retention window.
- `hello_ok` returns `resync = true`, or the sync endpoint returns `410`.
- Full resync. The timeline window for recent conversations is refreshed. Older messages are fetched on demand.

### 9.3 Laptop offline, user sends from phone

- The phone sends `m1` (seq 500). The owner commits it. Fan-out writes a user event for the laptop.
- The laptop reconnects. Its cursor covers the event. It fills conversation C from its watermark, receives `m1`, and inserts it.

### 9.4 Two devices, both offline, both send

- Phone sends `p1`, laptop sends `l1`, both offline. Each has its own outbox.
- Both reconnect in any order. The owner commits in arrival order (say `l1` = 600, then `p1` = 601).
- Each device gets the other's message through sync or live frame. Both display the same order: `l1`, then `p1`.
- The phone's pending `p1` moves into position 601 when its ack arrives. The laptop's `l1` was already at its position.

### 9.5 Sender's network drops after commit

- The message is committed at seq 700, but the ack is lost.
- The client, after its timeout, retries with the same `client_msg_id`.
- The dedupe lookup returns seq 700. The client sets the entry to `sent` with seq 700. No duplicate is displayed.

### 9.6 Background tab

- Browser throttles timers and may close the socket. The client treats `visibilitychange` as a sync trigger.
- On becoming visible: reconnect if needed, sync, fill the active conversation.

## 10. Conflicts

Messages are append-only in v1. There are no conflicting edits, so no merge logic is needed for message content.

Metadata (title, avatar, settings) is last-writer-wins by `version`. A client that updates metadata offline sends the change with `If-Match: <version>`. If the version is stale, the server returns `412`, and the client shows the server's value and asks the user to reapply if needed. This avoids silent overwrites.

Read cursors are monotonic `max`, so concurrent updates from several devices never move the cursor backwards.
