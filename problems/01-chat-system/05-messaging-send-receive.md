# 05 — Messaging: Send, Receive, and Delivery States

Covers FR-M1, FR-M2, FR-M5, FR-M6. Ordering rules are in [06](06-ordering-and-consistency.md). Offline behavior is in [07](07-offline-and-sync.md).

## 1. The send path at a glance

```mermaid
sequenceDiagram
  participant S as Sender client
  participant GW as Gateway
  participant MS as Message service (owner)
  participant PG as Postgres
  participant SC as ScyllaDB
  participant KF as Kafka
  participant FO as Fan-out

  S->>S: create local pending message (client_msg_id)
  S->>S: persist to outbox (IndexedDB)
  S->>GW: send frame
  GW->>MS: SendMessage (routed by conversation_id)
  MS->>MS: authorize, rate limit, membership check
  MS->>MS: dedupe claim (sender, client_msg_id)
  MS->>MS: allocate seq from leased block
  MS->>SC: insert message (LOCAL_QUORUM)
  MS->>KF: publish chat.messages.v1 (after commit)
  MS-->>GW: committed (message_id, seq, server_ts)
  GW-->>S: send_ack frame
  S->>S: outbox removes item, message status = sent
  KF->>FO: committed message
  FO->>SC: user events and inbox rows (small conversations)
  FO-->>GW: live frames to recipient devices
```

The sender's ack depends only on the commit (steps up to `MS-->>GW`). Fan-out work happens afterwards and cannot slow the sender.

## 2. Client side: optimistic send

### 2.1 Steps

1. The user presses Send. The composer generates `client_msg_id` (a ULID, generated once per send, never regenerated on retry).
2. A pending message is inserted into the active timeline with `status = pending`, `seq = null`, and `localOrder = (clientTime, client_msg_id)`. It renders at the bottom.
3. The message is written to the outbox table in IndexedDB in the same transaction as the timeline insert. This is what survives a reload or a crash.
4. If the socket is open and the conversation's outbox queue is empty, the frame is sent immediately. Otherwise the message waits in the queue (see [07](07-offline-and-sync.md) §4).
5. An ack arrives (`send_ack`). The timeline entry is updated in place: `seq` and `message_id` are set, `status = sent`. The entry does not move if the server seq is consistent with its position, which it always is for a message at the end of a fully synced timeline. The outbox entry is deleted.
6. If no ack arrives within 10 seconds, or the socket closes, the message stays in the outbox. It is retried with the same `client_msg_id`.

### 2.2 Pending messages and ordering

A pending message is not in the server order yet. It sits below all confirmed messages. When its ack arrives, the server `seq` is larger than every confirmed message the client has seen, unless another device's message arrived in the meantime. In that case the message moves into its server position. This is the only visible "move" in the system, and it happens only for pending messages, never for confirmed ones.

### 2.3 Status model

| Status | Meaning | Shown as |
|--------|---------|----------|
| `pending` | Local only. In outbox. | Clock icon |
| `sent` | Server committed the message (`seq` assigned). | Single tick |
| `delivered` | At least one recipient device acknowledged receipt (direct: that device). Groups: count of members who have. | Double tick |
| `read` | The recipient's read cursor is at or beyond `seq`. Groups: count of members. | Blue double tick |
| `failed` | Outbox retry window expired (72 h) or the server rejected it permanently (not a member, too long). | Red icon with retry action |

`delivered` and `read` are derived from the recipient's cursors (see §6), not from per-message acknowledgements. Cursors are cheaper: one number per conversation per user, instead of one event per message per device.

## 3. Server side: the write path

### 3.1 Gateway

- Authenticates the socket once, at connection time (see [10](10-api-design.md) §4).
- For a `send` frame: checks the frame schema, checks the socket's per-user rate limit, and forwards the command to the owner of the conversation's sequencer shard.
- Keeps the request ID so the eventual `send_ack` can be matched to the frame.
- Does not hold the send in memory across a reconnect. If the socket drops before the ack, the client retries the same `client_msg_id`.

### 3.2 Message service

Processing order matters. Each step has a defined failure mode.

| Step | Action | On failure |
|------|--------|------------|
| 1 | Validate: body length, UTF-8, type, UUID formats | `400` (not retried) |
| 2 | Rate limit per user (see [14](14-reliability-security-observability.md) §5) | `429` with `Retry-After` |
| 3 | Membership check against the membership cache. Cache TTL 5 s, invalidated on membership events. | `403 NOT_A_MEMBER` (not retried) |
| 4 | Dedupe lookup by `(sender_id, client_msg_id)`. If found with status `committed`, return the stored result (idempotent retry). If `pending`, wait briefly or return `409 IN_PROGRESS` (retryable). | Return stored result, or retryable error |
| 5 | Allocate `seq` from the conversation's leased block (in memory, most of the time). | If the shard lease is lost, `503` (retryable, routed elsewhere) |
| 6 | Build the message with `message_id = ULID()`, `server_ts = now()`, `membership_version`. | Cannot fail |
| 7 | Claim the dedupe record with status `pending`, containing the full message. Insert-if-not-exists (LWT). | If the claim exists, go to step 4 |
| 8 | Insert the message into `messages_by_conversation` at `LOCAL_QUORUM`. | Retry with backoff. Idempotent because the primary key `(conversation_id, bucket, seq)` is fixed by step 7. |
| 9 | Mark the dedupe record `committed`. | Retry. Harmless if repeated. |
| 10 | Publish to `chat.messages.v1` keyed by `conversation_id`. | Retry with backoff. Reconciler republishes messages in `committed` state without a fan-out marker (rare). |
| 11 | Return the result to the gateway. | |

Why the dedupe record stores the full message: if the service crashes after step 7, a retry from the client finds a `pending` record and can complete step 8 with the same `seq` and `message_id`. The result is the same message, not a second one. This is the core of idempotent sends.

Why step 8 is idempotent without a transaction: the primary key is fixed by the dedupe record, so a second insert of the same row overwrites it with identical content.

### 3.3 Cost note on the LWT

Step 7 is a lightweight transaction (Paxos round trips). It costs about four times a plain write. It runs once per send, and the partition key includes the sender, so contention is low. This is the most expensive single operation on the write path. It is measured in load tests before launch. The fallback, if it is too slow, is Redis `SET NX` as the first gate with the Cassandra write as the record of truth. The trade-off is recorded in [ADR-0002](adr/0002-message-storage.md).

## 4. Receive path (online)

### 4.1 Fan-out (small conversations, up to 256 members)

```text
on message committed (conversation C, message M):
  members = membership_cache.get(C)                // with version
  for each batch of 500 members (parallel):
      for each member U in batch:
          append user_event(U, type=message, conversation=C, seq=M.seq)    // durable
          update user_conversation_state(U): sort_ts, last_seq, preview
          batch: delete old inbox row(U), insert new inbox row(U)          // one partition
  for each member U (online check via session registry):
      group devices by gateway
      push frame "message" to each gateway with [device_ids, frame]        // live, best effort
  for each member U with no live device:
      publish push job (respecting mute)
```

The **durable** steps (`user_event`, state, inbox) are done for every member, online or not. The **live** step is an optimization on top. A device that misses the live frame finds the message through sync. This is the key property in [ADR-0004](adr/0004-sync-via-user-event-log.md).

### 4.2 Fan-out (large conversations, above 256 members)

- No per-member `user_event` or inbox write per message.
- Committed messages are published to a per-conversation pub/sub channel (`conv:{id}`) in Redis. Gateways subscribe on behalf of connected members who have the conversation open or pinned. The gateway forwards the frame to subscribed sockets only.
- Members who are offline learn of activity from the throttled inbox job and from the sync procedure (see [07](07-offline-and-sync.md) §6.3).

### 4.3 Gateway delivery

- The gateway writes the frame to each socket's outbound queue. The queue is bounded (1,000 frames or 1 MB).
- If a queue overflows, the gateway closes the socket with code `4008 RESYNC_REQUIRED`. The client reconnects and syncs. Nothing is lost, because the frame is also in the user event log.
- Frames carry the full message, so a client that gets a frame can render it without a fetch in the common case.

### 4.4 Client receive

```text
on frame "message" (conversation C, message M):
  if M.message_id already in timeline C: ignore (duplicate)
  insert M into timeline C sorted by seq
  if M.seq == watermark(C) + 1: watermark(C) = M.seq
  else if M.seq > watermark(C) + 1: schedule gap fill for C (see 07 §5)
  if conversation C is active and the user is at the bottom: keep scrolled to bottom
  else: increment "new messages" indicator
  send cumulative delivered ack for C at M.seq (debounced)
```

Insertion is by `seq`, so a message that arrives late (lower `seq` than what is shown) is placed in its correct position. The watermark decides only when to fetch, never what to display ([06](06-ordering-and-consistency.md) §5).

## 5. Echo to the sender's other devices

The sender's other devices must show the message too. The fan-out includes the sender's user ID, and the frame goes to all of the sender's devices except the originating device (which already has the message as `sent`). This is the same path as any recipient, with one exclusion.

## 6. Delivery and read states

### 6.1 Cursors

- `last_delivered_seq` per `(user, conversation)`: the highest `seq` any of the user's devices has received. Updated by the client's cumulative `delivered` frame.
- `last_read_seq` per `(user, conversation)`: the highest `seq` the user has displayed while the conversation was visible. Updated by `read` frames, debounced to at most one per second per conversation.

Both are monotonic. Writes use `max` semantics: a stale write never moves a cursor backwards. In ScyllaDB this is done with a read and a conditional update, or by accepting last-write-wins with a monotonic guard in the write path. The guard is in the service, not the store.

### 6.2 Deriving states

| Message state for sender | Derived from |
|--------------------------|--------------|
| `delivered` (direct) | Recipient `last_delivered_seq ≥ message.seq` |
| `read` (direct) | Recipient `last_read_seq ≥ message.seq` |
| Group `delivered` count | Number of members with `last_delivered_seq ≥ seq` (capped display for large groups) |
| Group `read` count | Number of members with `last_read_seq ≥ seq` |

For groups above 256 members, the UI shows no per-message read counts. It shows only the conversation's read state for the sender's own messages in aggregate, to keep reads cheap ([08](08-group-chat.md) §7).

### 6.3 Propagating receipts

When a cursor advances, the Message service writes it and publishes a `receipt` event to `chat.receipts.v1`. The sender's devices receive a `receipt_update` frame. The sender's timeline updates the status of messages with `seq ≤ new cursor`. Receipts are batched per conversation at most once per second.

## 7. Ephemeral events (typing)

Typing indicators are not stored and not written to Kafka.

- The client sends `typing` at most once every 3 seconds while the user types.
- The gateway forwards it to other members who have the conversation open, through the same Redis channel as large-group messages.
- Receivers expire the indicator after 5 seconds without a new `typing` frame.
- Offline users get nothing. Nothing is queued.

These events are best-effort by design. They reduce load, and their loss is invisible to the user.

## 8. Failure cases on the messaging path

| Failure | Observed by | Result | Recovery |
|---------|-------------|--------|----------|
| Socket drops after send, before ack | Client (ack timeout) | Message stays pending | Client reconnects, resends with same `client_msg_id`. Dedupe returns the original `seq`. |
| Message service crashes after commit, before ack | Client | Same as above | Same as above. Dedupe record is `committed`. |
| Message service crashes after claim, before insert | Client retry | Dedupe record `pending` | Retry completes insert with stored `seq` and `message_id`. |
| Commit succeeds, Kafka publish fails | Message service retry, reconciler | Fan-out delayed | Reconciler publishes committed messages without a fan-out marker. Clients still get them through sync. |
| Fan-out crashes mid-batch | Kafka (offset not committed) | Partial fan-out | Reprocess the whole message from the start. Reprocessing is not idempotent at the event level: it can append a second user event for the same message to some members. State and inbox writes are idempotent because they set values rather than add to them. Clients deduplicate events by `message_id`, so duplicates are harmless. |
| Gateway crashes | Clients (socket close) | Live frames lost for connected devices | Reconnect to another gateway. Sync from cursor. |
| Recipient device offline for days | Sync service | Fan-out already wrote the user event | Sync from cursor, or full resync after retention. |
| Session registry stale (device appears online but is gone) | Fan-out (push to gateway fails or returns not-found) | Live frame dropped | Durable path covers it. Registry entries expire after 60 s without heartbeat. |

Reprocessing a fan-out creates duplicate `user_event` rows for the same message. This is acceptable because the client deduplicates by `message_id`. Sync is therefore at-least-once, and the client makes it effectively exactly-once.

## 9. Latency budget (intra-region, p99)

| Segment | Budget |
|---------|--------|
| Client to gateway (network) | 60 ms (varies widely; not controlled) |
| Gateway to Message service | 5 ms |
| Dedupe claim (LWT) | 15 ms |
| Sequence allocation (in memory) | < 1 ms |
| Commit to Cassandra at LOCAL_QUORUM | 15 ms |
| Ack back to gateway and client (network) | 60 ms (uncontrolled) |
| **Server-side send ack** | **< 50 ms p99 target, under the 300 ms client budget (NFR-1)** |
| Commit to recipient socket (fan-out + gateway) | 150 ms p99 server-side (NFR-2) |
