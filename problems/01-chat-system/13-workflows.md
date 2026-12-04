# 13 — Functional Workflows

Each workflow lists the trigger, the actors, the steps, and the observable result. Sequence diagrams are included for the workflows where the order of steps matters. The design rules behind these flows are in [05](05-messaging-send-receive.md) to [08](08-group-chat.md).

## WF-1 Cold start (first load of the app)

**Trigger.** User opens the web app.

```mermaid
sequenceDiagram
  participant U as User
  participant APP as Web app
  participant DB as IndexedDB
  participant API as REST API
  participant GW as Gateway

  U->>APP: open app
  APP->>DB: open database, read session and cursors
  APP->>DB: read cached inbox (top 50)
  DB-->>APP: cached rows
  APP-->>U: render inbox from cache (stale)
  APP->>API: GET /v1/conversations?limit=30
  API-->>APP: fresh page + server_user_seq
  APP->>DB: upsert rows (state_version wins)
  APP->>API: POST /v1/ws/tickets
  API-->>APP: ticket
  APP->>GW: connect, hello (ticket, user_seq)
  GW-->>APP: hello_ok (resync = false or true)
  APP->>APP: run sync (WF-6)
  APP-->>U: inbox up to date, banner clears
```

**Steps.**

1. Open IndexedDB. If it fails, run in memory mode with a banner: "Offline storage is unavailable. Messages you send now may be lost if you close the tab."
2. Render the cached inbox. The UI is usable in one frame.
3. Fetch the first inbox page. Reconcile by `state_version`.
4. Request a WebSocket ticket. Connect and send `hello`.
5. If `hello_ok.resync` is true, run the full resync (see [07](07-offline-and-sync.md) §6.4) in the background. Otherwise run the normal sync.

**Result.** The inbox is current within about 300 ms on a warm network. The socket is live.

## WF-2 Open a conversation and load history

**Trigger.** User selects a conversation in the list.

1. Set `ui.activeConversationId`. Focus the composer.
2. Read the cached timeline window from IndexedDB (latest 50 messages). Render immediately.
3. Fetch `GET /v1/conversations/{id}/messages` with no cursor (latest page). Insert by `seq`.
4. If the watermark is behind `server_last_seq`, run gap fill ([06](06-ordering-and-consistency.md) §5.2).
5. Send a `read` frame for the highest visible `seq`, debounced by 1 second.
6. When the user scrolls to the top, fetch `before_seq = oldestSeq` (limit 50). Keep the scroll position by anchoring.

**Result.** The latest messages show from cache, then update. Older history loads on demand. The read cursor advances only for messages that have been displayed.

**Edge.** Conversation metadata shows the member count from the cache. If the user is not a member (removed while the app was closed), the response is `403` or `404`. The UI removes the conversation and shows a short notice.

## WF-3 Send a message (online)

```mermaid
sequenceDiagram
  participant U as User
  participant C as Client
  participant DB as IndexedDB
  participant GW as Gateway
  participant MS as Message service
  participant SC as ScyllaDB
  participant KF as Kafka

  U->>C: press Send
  C->>C: generate client_msg_id, build pending message
  C->>DB: transaction: outbox add, timeline pending add
  C-->>U: pending message at bottom (clock icon)
  C->>GW: send frame (client_msg_id, body)
  GW->>MS: SendMessage (routed by conversation_id)
  MS->>MS: membership check, rate limit, dedupe claim
  MS->>MS: allocate seq from leased block
  MS->>SC: insert message (LOCAL_QUORUM)
  MS->>KF: publish committed message
  MS-->>GW: committed (message_id, seq, server_ts)
  GW-->>C: send_ack
  C->>DB: transaction: outbox delete, timeline promote (status sent)
  C-->>U: single tick
```

**Steps.**

1. The user sends. The client creates the pending message and writes it to the outbox and the timeline in one transaction.
2. The client sends the frame when the outbox queue for that conversation is empty and the socket is live.
3. The service commits and acks. The client promotes the pending message.
4. Fan-out runs asynchronously (WF-4 on other devices).

**Result.** Sender sees the message immediately. The server acks in under 50 ms server-side (NFR-1). Status goes from pending to sent.

**Failure.** If no ack in 10 seconds, the message stays pending and is retried with the same `client_msg_id` (WF-5).

## WF-4 Receive a message (online)

**Trigger.** A committed message in a conversation the user belongs to.

1. Fan-out writes the user event and the inbox row for each member (small conversations), then pushes a `message` frame to each online device through the gateway.
2. The client receives the frame. If `message_id` is already known, it is dropped.
3. The client inserts the message by `seq`. If `seq = watermark + 1`, the watermark advances. If it is higher, a gap fill is scheduled.
4. If the conversation is active and the user is at the bottom, the view follows. Otherwise the "new messages" pill counts up.
5. A `conversation_update` frame arrives with the new inbox row. The inbox reorders.
6. The client sends a debounced `delivered` frame for the highest seq. The sender's device receives a `receipt_update` and advances the status to delivered.

**Result.** Live delivery in under 1 second end to end at p99 (NFR-2).

**Out-of-order case.** Frames for `seq 1207` arrive before `seq 1206`. The client inserts `1207`, sees a gap, schedules a fill after 250 ms. The fill returns `1206` (and anything else). Display is correct at every step.

## WF-5 Send while offline, then flush

```mermaid
sequenceDiagram
  participant U as User
  participant C as Client
  participant DB as IndexedDB
  participant GW as Gateway
  participant MS as Message service

  U->>C: send "a" (offline)
  C->>DB: outbox add (a), timeline pending (a)
  U->>C: send "b" (offline)
  C->>DB: outbox add (b), timeline pending (b)
  Note over C: connection is down
  C->>GW: reconnect after backoff
  GW-->>C: hello_ok
  C->>GW: send (a)
  GW->>MS: SendMessage (a)
  MS-->>GW: committed seq 1300
  GW-->>C: send_ack (a)
  C->>DB: remove a from outbox, promote a
  C->>GW: send (b)
  GW->>MS: SendMessage (b)
  MS-->>GW: committed seq 1301
  GW-->>C: send_ack (b)
  C->>DB: remove b, promote b
```

**Steps.**

1. Each send is persisted before it is shown. Survives reload and crash.
2. One message in flight per conversation (see [07](07-offline-and-sync.md) §4.1).
3. On reconnect, the outbox resumes with the head of each conversation.
4. Acks promote entries in order.

**Edge: ack lost, retry.** The server committed `a` at 1300, but the ack did not arrive. The client retries `a` with the same `client_msg_id`. The server returns the original `seq 1300` with `duplicate: true`. The client does not display a second copy.

**Edge: message expired.** Outbox entries older than 72 hours are marked `failed`. The conversation queue shows a retry action. Retrying creates a new `client_msg_id`.

## WF-6 Reconnect and catch-up

**Trigger.** Socket reconnects after any gap (offline, sleep, deploy).

1. Client sends `hello` with `user_seq` (the stored cursor).
2. Server returns `hello_ok` with `server_user_seq` and `resync`.
3. If `resync = true`, go to WF-7 (full resync). Otherwise:
4. Client calls `GET /v1/sync?cursor = user_seq − 50` (lookback) and pages until `has_more = false`.
5. For each event:
   - `message`: add the conversation to the fill set with its `seq_hint`.
   - `membership`: refresh metadata. Remove the conversation if the user was removed.
   - `conversation`: refresh metadata.
   - `receipt`: update read state.
6. Run the large-group check (see [07](07-offline-and-sync.md) §6.3).
7. Fill each conversation in the fill set from its watermark.
8. Persist the new cursor (`next_cursor`) only after all fills complete successfully, or after a fill failure is scheduled for retry. The cursor never moves past unfilled events.
9. Resume the outbox and the live stream.

**Result.** The device converges to the server state. Duplicate events are harmless.

**Edge: cursor older than retention.** The sync call returns `410`. The client runs WF-7.

## WF-7 Full resync

**Trigger.** Cursor outside retention (`410`), `hello_ok.resync = true`, or first login on an empty cache.

1. Pause the fill and sync workers. Keep the outbox and the live stream.
2. Fetch the inbox, all pages, up to a sanity limit (for example, 10,000 conversations). Replace inbox rows by `state_version`. Remove rows that are absent from the full server list.
3. For the top 100 conversations by `sort_ts`, fetch the latest 50 messages and merge into the timeline window.
4. Set the cursor to `server_user_seq` returned by the first inbox page. Events after that are handled by sync, which covers anything committed during the resync.
5. Resume workers. Flush the outbox.

**Result.** Current inbox and recent timelines. Older history is fetched on demand.

**Important.** Local messages that are not on the server (pending outbox entries) are never removed. Full resync does not delete local data except stale inbox rows and message windows outside the current view.

## WF-8 Add a member while messages are flowing

```mermaid
sequenceDiagram
  participant AD as Admin client
  participant CS as Conversation service
  participant PG as Postgres
  participant KF as Kafka
  participant RL as Outbox relay
  participant MS as Message service
  participant FO as Fan-out
  participant NM as New member client

  AD->>CS: POST /members (If-Match 12)
  CS->>PG: transaction: insert member, members_version 13, membership_events row
  CS-->>AD: 200 (version 13)
  CS->>KF: membership changed
  KF->>FO: invalidate membership cache
  RL->>MS: system message "Ana added Ben"
  MS->>MS: seq 1400 (system)
  MS->>PG: relayed_seq 1400, joined_at_seq 1400 for Ben
  MS->>KF: committed system message
  KF->>FO: fan-out to members (version 13)
  FO-->>NM: live frame (system message, seq 1400)
  Note over FO: messages committed before 1400 are not sent to Ben
```

**Steps.**

1. The admin's add is committed to Postgres with a version bump.
2. The relay writes the system message through the sequencer. Its `seq` is the join point.
3. Fan-out uses the membership at `version 13` for the system message. Ben receives the system message, and the messages after it.
4. Ben's history query uses `joined_at_seq = 1400`, so earlier messages are not returned.

**Race.** A message at seq 1399 was committed just before the add. It was fanned out to the membership at its own version (12), so Ben does not receive it. Ben's history filter also excludes it.

**Race.** A message at seq 1401 from another member was sent during the add. Ben receives it, because it was committed after his join point and the membership at its commit includes him.

## WF-9 Remove a member

1. Admin sends `DELETE /members/{userId}` with `If-Match`.
2. Conversation service commits (version bump, `left_at` set, `left_at_seq` set when relayed).
3. Membership cache is invalidated through `chat.membership.v1`. Within 5 seconds at most, sends from the removed member are rejected.
4. Fan-out stops delivering to the removed member immediately after the membership cache update.
5. The removed member's devices receive a `membership_update` frame or see the change on sync. The conversation is removed from their inbox and becomes read-only in the cache.

**Result.** The removed member cannot read new messages or send. Historical messages remain on their device and on the server, up to `left_at_seq`.

See [08](08-group-chat.md) §2.2 for the race between removal and an in-flight send.

## WF-10 Read receipts

1. The client sends `read` with the highest visible `seq`, at most once per second per conversation.
2. The Message service updates `user_conversation_state.last_read_seq` with the monotonic rule.
3. A `receipt` event goes to the user's other devices (user event with type `receipt`) and to the conversation's receipt topic.
4. Other members' clients update the sender's message statuses to read for `seq ≤ last_read_seq`.
5. Unread badges for the user's other devices clear.

**Result.** Receipts are cheap: one cursor per user per conversation, not one event per message.

## WF-11 Create a direct conversation

1. Client calls `POST /v1/conversations` with `type: direct` and the partner ID.
2. Conversation service computes `direct_key` and inserts. A unique violation means the conversation already exists, so it reads and returns it.
3. Both members receive a `conversation_update` for the new inbox row. The creator sees it immediately in the response.
4. Concurrent creates from both sides resolve to the same ID.

**Result.** One direct conversation per pair, no matter how many times or from where it is created.

## WF-12 Create a group

1. Client calls `POST /v1/conversations` with `type: group`, a title, member IDs, and an `Idempotency-Key`.
2. Conversation service inserts the conversation, the owner, and the initial members in one transaction. It records the idempotency key.
3. The creation system message is relayed (same path as WF-8).
4. Each initial member receives the new conversation through the normal inbox and membership events.

**Retry.** A repeated request with the same key returns the original conversation.

## WF-13 Post in an announcement group

1. An admin sends a message. The Message service checks the role and commits as normal.
2. A regular member sends. The Message service rejects with `403 POSTING_NOT_ALLOWED` before allocating a sequence number. No `seq` is consumed.
3. The client shows the outbox entry as failed with the reason. It is not retried automatically, because it is not transient.

## WF-14 Typing indicator

1. The client emits `typing` at most every 3 seconds while the composer changes.
2. The gateway publishes to the conversation's ephemeral channel. No storage, no Kafka.
3. Receivers display "Ana is typing…" for 5 seconds after the last event.
4. Offline users receive nothing.

## WF-15 Sign out

1. Client closes the socket with `1000`. The gateway deregisters the device.
2. The client calls `POST /v1/auth/logout` (owned by the identity service).
3. The local database is cleared unless the user chose to keep an encrypted cache. Pending outbox entries trigger a warning before clearing.
4. The device's entry in `devices` is revoked. Its push token is removed. Events for the device stop being pushed. The user event log is kept for the user's other devices.
