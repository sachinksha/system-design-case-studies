# 15 — Extensions and Roadmap

Each extension states what it changes in v1, what must be prepared now, and the recommended order. The point of the v1 design is that none of these require rewriting the message path.

## 1. Extension table

| # | Extension | Change to v1 | Prepared in v1 by | Effort | Priority |
|---|-----------|--------------|-------------------|--------|----------|
| E1 | Media messages (images, video, files, voice) | New message types. Upload via pre-signed URL to object storage. Message stores a blob reference, thumbnail, and dimensions. Fan-out and sequencing unchanged. | `type` column, body as opaque JSON for typed payloads | Medium | P1 |
| E2 | Edit message | New `version` on message, edit creates a new row in `message_edits`, the base row stays for ordering. Clients replace display text by `message_id` and highest version. | `version` column reserved, `message_id` stable | Small | P1 |
| E3 | Delete message (for me, for everyone) | "For me": client-side hide plus a per-user `hidden` record. "For everyone": tombstone flag on message, body cleared by a job, system message optional. | `deleted` flag, body cleared on tombstone | Small | P1 |
| E4 | Reactions | Separate table `reactions_by_message` (partition by `(conversation_id, bucket)` and `message_id`), counted per emoji. Live frame `reaction_update`. | `message_id` stable and indexed | Small | P2 |
| E5 | Replies and quotes | `reply_to_message_id` field. Quoted preview denormalized at send time so the quote survives deletion. | `message_by_id` table | Small | P2 |
| E6 | Forwarding | New message with `forwarded_from` metadata. Media is re-referenced, not copied. | Blob references (E1) | Small | P2 |
| E7 | Threads | Thread is a sub-sequence: `thread_id` plus its own `thread_seq` allocated by the same sequencer for the conversation. The main timeline shows a summary. | Sequencer is per conversation, so a second counter fits | Medium | P3 |
| E8 | Full-text search | Async indexer consumes `chat.messages.v1` into OpenSearch or similar. Access check uses membership with `joined_at_seq` and `left_at_seq` as filters. | Kafka topic keyed by conversation, `joined_at_seq` on membership | Medium | P1 |
| E9 | Pipelined sends | Client sends several messages per conversation with a client sequence (`client_seq`). Server rejects gaps and reorders within a short window per device. | `client_msg_id` idempotency | Medium | P3 |
| E10 | End-to-end encryption | Body becomes ciphertext. Client-side key management. Group key rotation in the membership transaction. Server cannot generate previews or search. | Body opaque to sequencer and fan-out (ADR-0001) | Large | P2 (product-driven) |
| E11 | Multi-device without phone online | Each device has independent keys and its own sync cursor (already the case). Device linking protocol. | Per-device cursors and `device_id` | Large | P2 |
| E12 | Multi-region active-active | Conversations keep a home region. Replicate messages asynchronously across regions. Conflict-free by design, because the sequence is owned by one region at a time. Failover reassigns the home region under an epoch. | Home region concept (A7), epoch-based fencing (ADR-0001) | Large | P2 |
| E13 | Broadcast channels (millions of followers) | Pull-only delivery. Clients fetch on open and on push hint. Fan-out writes a single channel event. | Large-group path (ADR-0003) | Medium | P3 |
| E14 | Scheduled messages | Stored in a scheduler table keyed by send time. The scheduler submits through the normal send path with a stable `client_msg_id`. | Idempotent sends | Small | P3 |
| E15 | Presence and last seen | Heartbeat-based presence in Redis. Privacy setting controls visibility. Fan-out to contacts only, coalesced. | Session registry | Medium | P2 |
| E16 | Read receipts privacy | Per-user setting. Stop writing read cursors for users who opted out. Senders see "delivered" only. | Cursor model | Small | P2 |
| E17 | Voice and video calls | Separate signaling service (over the same WebSocket). Media over WebRTC with a TURN relay. Call events are messages with `type = call`. | `type` field, WebSocket transport | Large | P3 |
| E18 | Pinned messages and polls | Pinned: membership-level role check, a pinned-messages table keyed by conversation. Polls: a message type with votes in a separate table with idempotency per voter. | `type` field | Medium | P3 |
| E19 | Bots and integrations | Bot is a user with a token. Uses the same send path and rate limits, with its own quotas. Webhooks for inbound events from `chat.messages.v1`. | Public API design (v1 conventions) | Medium | P3 |
| E20 | Message retention policies | Per-conversation TTL on messages. Bucket partitions are dropped by a job, plus membership history kept for auditing. | Bucket partitioning | Small | P2 |
| E21 | Cold storage tiering | Buckets older than N months move to a cheaper store. Read path checks tier. | Bucket-based partitions | Medium | P3 |
| E22 | Pipelined inbox with per-folder views | Folders as labels on the state table, separate inbox partitions per folder. | Inbox and state separation | Small | P3 |

## 2. Detail on the most important extensions

### 2.1 Edits and deletes (E2, E3)

Edits and deletes must not change `seq`. They change content, not order. The design:

- A message row is immutable in its ordering fields (`conversation_id`, `bucket`, `seq`, `message_id`, `server_ts`).
- An edit writes a new row to `message_edits` with `(message_id, edit_version)` and the new body. The base row is updated with `current_version` through a conditional write.
- Clients apply the highest `edit_version` for a `message_id`. Live frames `message_edit` carry the new body and version. The order is unchanged.
- Delete for everyone sets `deleted = true` and clears the body in a background job. The message stays in the sequence, so the timeline shows "This message was deleted" in place. Clients replace the body with the placeholder on receipt.
- Edits and deletes are authored events. They are subject to the same membership checks as sends, and they are idempotent by `(message_id, edit_version)`.
- A time window for edits (for example, 15 minutes) is enforced on the server by comparing `server_ts`.

### 2.2 Full-text search (E8)

- Search is eventually consistent, with a lag target of 10 seconds.
- The indexer consumes `chat.messages.v1` and indexes the body keyed by `message_id`, with `conversation_id` and `seq` as filter fields.
- A query runs in two steps: the search engine returns candidate `message_id`s for conversations the user is in, and the service verifies membership and the `joined_at_seq` window. Verification is necessary because the index does not know about membership changes that happened after indexing.
- Deletions and edits are indexed as updates. Deleted content is removed from the index by the same consumer.
- Privacy: search index holds message bodies. It is encrypted at rest, its access is audited, and it follows the same retention rules as messages.
- With E2EE (E10), search moves to the client, using a local index over the decrypted timeline.

### 2.3 Multi-region active-active (E12)

v1 keeps each conversation's sequencer in one home region (A7). The extension keeps that rule and adds:

- **Replication.** Messages replicate asynchronously to other regions. A reader in another region reads the replica. A send from another region is forwarded to the home region, which adds latency for that sender only.
- **Epochs.** The home region has an epoch in the conversation directory. A failover increments the epoch. Sequencers in the old region fence themselves by the epoch check already in the block allocation.
- **Gaps across regions.** Failover may skip a range of messages not yet replicated. The new home region's sequence starts after the highest replicated `seq` plus a safety margin (one block). Messages in the skipped range that arrive later are inserted by `seq` on clients, which is already supported. This is the one place where the ordering rule relies on "insert by seq, never by arrival", and it is why that rule is fixed in v1.
- **Conflict.** There is no write conflict on messages, because the home region alone assigns `seq`. Metadata uses versioned writes that replicate with the version, and the last writer by version wins.

### 2.4 Pipelined sends (E9)

Client-side pipelining adds a `client_seq` per device per conversation. The server keeps a small window (for example, 16) of expected `client_seq` values per device and conversation. Frames within the window may arrive out of order, and the server reorders them before allocating `seq`. Gaps beyond the window are rejected with a retryable error.

This avoids head-of-line waiting for ack round trips. The cost is server state per device per active conversation, which is bounded by the window and expired on inactivity.

### 2.5 End-to-end encryption (E10)

What changes:

- The body in `messages_by_conversation` is ciphertext per recipient or per group epoch.
- Fan-out and sequencer do not read the body. They already treat it as opaque (ADR-0001), so ordering is unchanged.
- Previews in the inbox are generated on the client, so the inbox preview column (denormalized in `inbox_by_user`) is replaced by a placeholder or a locally computed value. The server-side preview is removed.
- Push notifications carry a generic body, and the app decrypts on open.
- Group membership changes must rotate the group key. The key distribution is part of the membership transaction, and the system message carries the epoch number. Removed members never receive the new epoch's key.
- Search and abuse classification move to the client or to metadata-only signals.

What does not change: sequencing, dedupe, sync, delivery, cursors, and the membership model.

## 3. Roadmap

| Phase | Scope | Exit criteria |
|-------|-------|---------------|
| **Phase 0** | Design review, ADRs accepted, prototype of sequencer and fencing with model checks | Model checks pass. Prototype sustains 10,000 sends/s across 256 shards. |
| **Phase 1 (v1)** | Text messages, 1:1 and groups up to 256 (small path), inbox, sync, offline, receipts | All v1 SLOs met in staging at 3x peak for 72 hours. Chaos suite passes. |
| **Phase 2** | Large groups (E13 pull path), edits and deletes (E2, E3), replies (E5), reactions (E4), full-text search (E8), presence (E15), retention policies (E20) | Large group at 100,000 members delivers within SLO in staging. |
| **Phase 3** | Media (E1), forwarding (E6), privacy controls (E16), multi-device linking (E11) | Media upload success above 99.9%. Device linking tested end to end. |
| **Phase 4** | E2EE (E10) if product-driven, multi-region active-active (E12), calls (E17) | Region failover game day passes with RPO and RTO in [14](14-reliability-security-observability.md). |
| **Later** | Threads, polls, scheduled messages, bots, cold storage tiering, pipelined sends | Driven by product metrics |

## 4. Things we deliberately did not decide yet

These need product input or measurement before a design is chosen:

- **Exact large-group threshold.** 256 is a starting point. It should be revisited from fan-out lag measurements per group size.
- **Message retention default.** Indefinite is the default in the design. Legal and cost requirements may change it.
- **Read receipt semantics in large groups.** Whether to show any per-member read state at all.
- **Client storage limits.** How many messages per conversation to keep offline by default, and how to present eviction.
- **Notifications policy.** Mention-only push for large groups is likely, but the rules are product decisions.

## 5. How to evaluate a new extension

Use the same criteria as the core design ([01](01-problem-and-assumptions.md) §5). In addition, ask:

1. Does it change `seq` or ordering? If yes, it needs an ADR and a model check.
2. Does it add a per-member write to a large-group path? If yes, it must stay on the pull path.
3. Does it add data to the user event log or inbox? If yes, check tombstone and partition impact.
4. Does it store content the server must read? If yes, check against the E2EE path.
5. Does it add a new cursor or counter? If yes, make it monotonic and idempotent.
