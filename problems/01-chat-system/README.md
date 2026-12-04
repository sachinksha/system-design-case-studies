# 01 — Chat System (1:1 and Group Messaging)

> Design a WhatsApp-Web-style chat system: an inbox of conversations, an unbounded message history per conversation, real-time send and receive across multiple devices, correct ordering under concurrency, offline catch-up, and group chat. Text messages only in v1.

The hard parts are not the WebSocket or the database. They are:

1. **Ordering.** Every device must show the same message order in a conversation, even when messages cross in flight, arrive out of order, or are sent at the same instant.
2. **Durability across offline periods.** A device that was offline for days must catch up without gaps or duplicates.
3. **Group fan-out.** One message in a 1,000-member group is 1,000 deliveries. A group of 100,000 cannot be handled the same way as a group of 3.
4. **Membership changes racing with messages.** A removed member must not receive new messages. A message sent just before a member joined must not leak to them.

## TL;DR of decisions

| Area | Decision | Doc |
|------|----------|-----|
| Ordering | Server assigns a monotonic `seq` per conversation from leased blocks. Client timestamps are never used for ordering. | [06](06-ordering-and-consistency.md), [ADR-0001](adr/0001-sequence-allocation.md) |
| Idempotency | Client-generated `client_msg_id` is deduplicated per sender. Retries return the original result. | [05](05-messaging-send-receive.md), [06](06-ordering-and-consistency.md) |
| Message storage | ScyllaDB/Cassandra, partitioned by `(conversation_id, bucket)` where `bucket = seq / 5000`. Bounded partitions for infinite history. | [11](11-database-design.md), [ADR-0002](adr/0002-message-storage.md) |
| Fan-out | Hybrid. Fan-out-on-write (per-user event) for direct and groups up to 256. Pull-based for larger groups. | [05](05-messaging-send-receive.md), [ADR-0003](adr/0003-hybrid-fan-out.md) |
| Live delivery | Best-effort push over WebSocket through a gateway fleet. Never the only copy of a message. | [03](03-high-level-design.md) |
| Offline catch-up | Per-user, monotonic event log (`user_seq`). Clients sync from a cursor. Gap-filling per conversation as a second safety net. | [07](07-offline-and-sync.md), [ADR-0004](adr/0004-sync-via-user-event-log.md) |
| Client timeline | Messages are stored sorted by `seq`. A watermark drives gap-filling. Late arrivals are inserted, not rejected. | [07](07-offline-and-sync.md), [09](09-low-level-design.md) |
| Inbox | Denormalized per-user inbox table sorted by `sort_ts`, keyset paginated. | [04](04-conversation-listing.md) |
| Membership | Postgres as source of truth, with a monotonic `members_version`. Membership changes become system messages in the same sequence. | [08](08-group-chat.md) |
| Metadata | PostgreSQL for users, conversations, membership, leases. Redis for caches and session registry. | [11](11-database-design.md) |
| Frontend | Normalized store, IndexedDB persistence, virtualized lists, batched socket updates. | [12](12-frontend-design.md) |

## Reading order

1. [01 Problem and assumptions](01-problem-and-assumptions.md)
2. [02 Requirements and capacity](02-requirements.md)
3. [03 High-level design](03-high-level-design.md)
4. [04 Conversation listing](04-conversation-listing.md)
5. [05 Messaging: send and receive](05-messaging-send-receive.md)
6. [06 Ordering and consistency](06-ordering-and-consistency.md)
7. [07 Offline and sync](07-offline-and-sync.md)
8. [08 Group chat](08-group-chat.md)
9. [09 Low-level design](09-low-level-design.md)
10. [10 API design](10-api-design.md)
11. [11 Database design](11-database-design.md)
12. [12 Frontend design](12-frontend-design.md)
13. [13 Workflows](13-workflows.md)
14. [14 Reliability, security, observability](14-reliability-security-observability.md)
15. [15 Extensions and roadmap](15-extensions-and-roadmap.md)
16. [16 Implementation structure](16-implementation-structure.md)

## Glossary

| Term | Meaning |
|------|---------|
| Conversation | A container of messages. Type `direct` (exactly two users) or `group`. Identified by a UUID. |
| Member | A user who belongs to a conversation at a given `membership_version`. |
| Device | One installed client of a user (a browser tab profile, a phone, a desktop app). Each device has its own connection and its own sync state. |
| Message | An immutable record with a server-assigned `message_id`, a per-conversation `seq`, and the sender's `client_msg_id`. |
| `message_id` | 128-bit ULID. Globally unique and roughly time-sortable. Used as an identifier, never for ordering. |
| `seq` | Per-conversation sequence number, strictly increasing, unique. May contain gaps (see ADR-0001). This is the ordering key. |
| `client_msg_id` | Client-generated ULID for idempotency. Stable across retries of the same send. |
| Sequencer | The Message Service instance that owns a conversation's sequence shard and allocates `seq` values. |
| Lease block | A reserved range of `seq` values, for example 101 to 200, allocated to one sequencer. |
| `user_seq` | Per-user, monotonic counter for the user event log. The sync cursor. |
| Watermark | A client's `contiguousSeq` for a conversation: the highest `seq` for which all lower messages are known. Used only to decide when to fill gaps. |
| Hybrid fan-out | Fan-out-on-write for small groups, pull-on-read for large groups. |
| Gateway | A WebSocket server that holds client connections and pushes frames to them. |
