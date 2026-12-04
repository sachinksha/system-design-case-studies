# 11 — Database Design

The complete DDL is in `schema/postgres.sql` and `schema/cassandra.cql`. This document explains the choices, the access patterns each table serves, and how partitions, retention, and hot spots are handled.

## 1. Polyglot storage at a glance

| Store | Technology | Owns | Write rate (peak) | Read pattern |
|-------|------------|------|-------------------|--------------|
| Metadata | PostgreSQL 16, sharded by `conversation_id` (conversations, members, membership events, leases) and by `user_id` (devices) | Authoritative metadata and membership | About 2,000/s (membership, leases, metadata) | Point reads and small range reads |
| Messages and per-user state | ScyllaDB (or Cassandra 4.x) | Messages, dedupe, user event log, inbox, user conversation state | About 70,000/s messages; about 200,000/s event and inbox writes | Partition range reads by key |
| Caches and ephemeral | Redis Cluster | Session registry, metadata cache, membership cache, counters, rate limits, WebSocket tickets, pub/sub | About 300,000 ops/s | Point reads |
| Event bus | Kafka | Committed messages, membership changes, receipts, push jobs | About 70,000 msg/s | Consumer groups |

Why two primary stores: messages and inbox are written at the rate of deliveries and need linear horizontal scale, so they live in a wide-column store. Membership and leases need multi-row transactions and constraints, so they live in Postgres.

## 2. PostgreSQL

Full DDL: [`schema/postgres.sql`](schema/postgres.sql).

### 2.1 Tables

| Table | Key | Purpose | Notes |
|-------|-----|---------|-------|
| `users` | `user_id` | Profile basics | Read-heavy, cached in Redis |
| `devices` | `device_id`, index on `user_id` | Registered devices, platform, push token | Push token is encrypted at rest |
| `conversations` | `conversation_id`, unique `direct_key` | Metadata, versions, sequencer shard and block | `seq_block_end` is authoritative for sequencing. `last_seq_hint` is best-effort. |
| `conversation_members` | `(conversation_id, user_id)`, partial index on active members by user | Membership with role, join and leave sequence positions, mute | Source of truth for membership |
| `membership_events` | `event_id`, unique `(conversation_id, version)` | Ordered membership changes and their relay state | `relayed_seq` is set when the system message is written |
| `seq_shards` | `shard_id` | Ownership, epoch, lease expiry | 1,024 rows |
| `create_requests` | `(user_id, idempotency_key)` | Idempotent group creation | TTL by cron, 24 hours |

### 2.2 Key decisions

- **`direct_key` unique constraint.** A direct conversation's key is `least(uid_a, uid_b) || ':' || greatest(uid_a, uid_b)`. Two concurrent creates for the same pair collide on the unique constraint, and both callers receive the same conversation ID. This is the race-free way to make "start a chat" idempotent.
- **`version` on `conversations` and `members_version`.** Metadata updates use `WHERE version = :expected`. Membership changes increment `members_version` in the same transaction that inserts the membership event, so the version and the event are always consistent.
- **`joined_at_seq` and `left_at_seq` are on membership.** They are the visibility boundary for history. They are set from the relayed system message, so they are sequence positions, not timestamps.
- **Sequence block fencing.** Block allocation is a compare-and-set on `conversations.seq_block_end`, joined to `seq_shards` for epoch fencing (see [06](06-ordering-and-consistency.md) §3.2). One row write per 100 messages.
- **No messages in Postgres.** Keeping the message store out of Postgres avoids mixing a huge append-only log with transactional metadata.

### 2.3 Partitioning and scale

- **Metadata** is sharded by `conversation_id` (hash). Conversation-scoped queries (members, events, leases) stay on one shard.
- **Devices** are sharded by `user_id`.
- Cross-shard queries are not needed on the hot path. Inbox assembly reads Cassandra and then batches metadata by ID through Redis, falling back to Postgres by ID set.
- Expected size: 3 billion memberships. Each row is about 120 bytes, so about 360 GB before indexes. Partitioned across 64 primaries, that is about 6 GB per shard.

### 2.4 Typical queries

```sql
-- Active members of a conversation (fan-out, cache miss)
SELECT user_id, role, muted_until FROM conversation_members
WHERE conversation_id = $1 AND left_at IS NULL;

-- Caller's active conversations (membership check on cache miss)
SELECT conversation_id FROM conversation_members
WHERE user_id = $1 AND left_at IS NULL;

-- Allocate next block (see 06 section 3.2)
UPDATE conversations c SET seq_block_end = $new
FROM seq_shards s
WHERE c.conversation_id = $cid AND c.seq_block_end = $old
  AND s.shard_id = c.seq_shard_id AND s.owner_instance = $me AND s.epoch = $epoch
RETURNING c.seq_block_end;

-- Next membership version (inside the change transaction)
UPDATE conversations SET members_version = members_version + 1, version = version + 1
WHERE conversation_id = $1 AND version = $expected
RETURNING members_version;
```

## 3. ScyllaDB / Cassandra

Full CQL: [`schema/cassandra.cql`](schema/cassandra.cql).

### 3.1 Access patterns to tables

| # | Access pattern | Table | Partition key | Clustering |
|---|----------------|-------|---------------|-----------|
| A1 | Latest page of a conversation | `messages_by_conversation` | `(conversation_id, bucket)` | `seq DESC` |
| A2 | Page backwards from a seq | `messages_by_conversation` | `(conversation_id, bucket)` | `seq < ?` |
| A3 | Page forwards from a seq (gap fill) | `messages_by_conversation` | `(conversation_id, bucket)` | `seq > ?` (may span buckets) |
| A4 | Message by ID (for references, replies later) | `message_by_id` | `message_id` | none |
| A5 | Dedupe lookup and claim | `client_msg_dedupe` | `(sender_id, client_msg_id)` | none |
| A6 | Sync events after a cursor | `user_events` | `user_id` | `user_seq ASC` |
| A7 | Inbox page | `inbox_by_user` | `user_id` | `(sort_ts DESC, conversation_id)` |
| A8 | Per-user state for a set of conversations | `user_conversation_state` | `user_id` | `conversation_id` |

### 3.2 Partition sizing

| Table | Partition | Bound | Estimate |
|-------|-----------|-------|----------|
| `messages_by_conversation` | `(conversation_id, bucket)` | 5,000 rows | About 1 MB (200 B per row). A very active conversation has one partition per 5,000 messages. |
| `user_events` | `user_id` | 7 days of events | Typical user: 2,000 events/day → 14,000 rows, about 1.1 MB. Heavy user (large groups excluded): up to 50,000 rows, about 4 MB. |
| `inbox_by_user` | `user_id` | Conversations of the user | 60 average, 5,000 worst case, about 500 KB |
| `user_conversation_state` | `user_id` | Same | Same |
| `client_msg_dedupe` | `sender_id` | 7 days of sends | Heavy sender: 40,000 sends/day → 280,000 rows, about 40 MB. Acceptable, but monitored. |

The bucket size of 5,000 is the lever for message partitions. A larger bucket means fewer partitions per conversation and bigger reads. A smaller bucket means more partitions and more reads for a long history. 5,000 gives a read of about 50 messages in one partition, and keeps partitions around 1 MB.

### 3.3 Why `bucket = seq / 5000`

Bucketing by time (the common pattern) fails here, because a large group can produce millions of messages in one day, and a quiet group can produce one message in a month. Bucketing by `seq` gives every conversation partitions of the same size, regardless of activity. The bucket is computed from `seq`, so it needs no lookup. Gap-fill reads that cross a boundary issue one query per bucket, which is bounded by the fill size.

### 3.4 Hot partitions

- **Hot conversation.** A conversation with 1,000 messages per second writes to one bucket at a time. That is one partition, which Cassandra handles because writes are sequential in `seq`. The owner and the replicas take the load. Large groups are rate-limited (50 sends per second per conversation), so the partition's write rate is bounded.
- **Hot user.** A user with thousands of conversations has a wide inbox partition. The inbox read touches only the top rows, so this is a read-side cost only. Writes spread across the user's rows.
- **Hot sender dedupe.** A bot or integration that sends heavily has one dedupe partition with a high LWT rate. Rate limits apply first. Such senders can be moved to a separate dedupe keyspace if needed.

### 3.5 Writes and consistency

| Operation | Consistency | Why |
|-----------|-------------|-----|
| Message insert | `LOCAL_QUORUM` | Durability before ack |
| Dedupe claim | LWT (Paxos, `LOCAL_SERIAL`) | Exactly-once claim per sender and client ID |
| Dedupe mark committed | LWT | Only moves forward from `pending` |
| User event insert | `LOCAL_QUORUM` | Durability for offline catch-up |
| Inbox batch and state update | `LOCAL_QUORUM`, single-partition logged batch | Atomic move of the inbox row and state |
| Sync read | `LOCAL_QUORUM` | Correct cursor semantics |
| History read (latest page) | `LOCAL_QUORUM` | Read-your-writes for the sender |
| Inbox read | `LOCAL_ONE` acceptable | Staleness is allowed (A14) |

### 3.6 Inbox moves and tombstones

Each message in a small conversation moves one inbox row per member. The move is a delete plus an insert in one partition. Every move leaves a tombstone. At 5.6 billion deliveries per day, tombstones are a real compaction cost.

Mitigations:

- Use leveled compaction (LCS) for `inbox_by_user`, so tombstones are removed quickly within a level.
- Coalesce moves: if a user has several messages in the same conversation within one second, only the last move is written (the fan-out batches per user per conversation).
- Monitor `tombstone_warnings` and `droppable_tombstone_ratio` per table. The alert threshold is set before launch.
- As a fallback, the top-N inbox for very active users can be served from a Redis sorted set, rebuilt from Cassandra on miss. This is not in v1.

## 4. Redis

| Key pattern | Type | TTL | Purpose |
|-------------|------|-----|---------|
| `presence:devices:{user_id}` | Hash (`device_id → gateway_id`) | 60 s, refreshed by heartbeat | Session registry |
| `meta:conv:{conversation_id}` | String (JSON) | 10 min, invalidated on change | Conversation metadata cache |
| `members:{conversation_id}` | Set plus version string | 5 min, invalidated by membership events | Membership cache for sends and fan-out |
| `uevt:{user_id}` | Counter | None (reseeded from Cassandra on loss) | `user_seq` allocator |
| `rl:{scope}:{id}:{window}` | Counter | Window length | Rate limits |
| `wsticket:{ticket}` | String | 60 s, single use (deleted on use) | WebSocket authentication |
| `conv:{conversation_id}` | Pub/sub channel | None | Large-group live frames |
| `typing:{conversation_id}:{user_id}` | String | 5 s | Typing indicator state |

Redis is not a source of truth for anything. Every key can be rebuilt from Postgres or Cassandra, or is ephemeral by design. The `uevt` counter is the one exception that needs care: after data loss, it is reseeded from `MAX(user_seq)` in `user_events` plus one, which keeps the sequence monotonic.

## 5. Kafka

| Topic | Key | Partitions | Retention | Producers | Consumers |
|-------|-----|------------|-----------|-----------|-----------|
| `chat.messages.v1` | `conversation_id` | 512 | 3 days | Message service | Fan-out, reconciler, future search indexer, analytics |
| `chat.membership.v1` | `conversation_id` | 128 | 7 days | Conversation service (via relay) | Fan-out (cache invalidation), Message service (cache), Gateway (subscriptions) |
| `chat.receipts.v1` | `conversation_id` | 128 | 1 day | Message service | Fan-out (receipt push) |
| `chat.push.v1` | `user_id` | 256 | 1 day | Fan-out | Push service |

Ordering: keying by `conversation_id` gives per-conversation order, which is what fan-out needs. Keying by `user_id` for push gives per-user ordering of notifications.

Partition count is set so that one consumer thread handles at most 10,000 messages per second under peak load, with headroom for two times the peak.

## 6. Retention and deletion

| Data | Retention | Mechanism |
|------|-----------|-----------|
| Messages | Indefinite by default. Per-conversation TTL is an extension. | Tiering to cold storage after 1 year (extension) |
| Membership events and joined/left seq | Indefinite | Required for history visibility |
| `user_events` | 7 days | Cassandra TTL |
| `client_msg_dedupe` | 7 days | Cassandra TTL |
| `message_by_id` | Same as messages | Deleted with message (purge job) |
| Inbox and state | Until conversation leave or user deletion | Explicit deletion |
| `create_requests` | 24 hours | Cron deletion |
| Kafka topics | 1–7 days | Topic retention |
| Redis caches | As listed | TTL |
| Backups | 35 days point-in-time for Postgres. Snapshots for Cassandra, see [14](14-reliability-security-observability.md) §2. | |

Account deletion (GDPR-style) removes the user's devices, their inbox and state, their user events, and their membership rows. Messages they sent are retained in the conversation with the sender's identity replaced by a tombstone user (`deleted_user`), so other members keep their history.

## 7. Schema evolution

- **Postgres:** migrations are forward-only, expand-and-contract. Add a column, backfill, switch reads, then drop.
- **Cassandra:** columns can be added, not removed or retyped. A breaking change creates a new table and dual-writes during migration. `schema_version` is stored in the `body` JSON for system messages, not as a column.
- **Event contracts:** `schema_version` in the payload. Consumers accept the versions they know and skip the rest with a metric.

## 8. Index and query cost summary

| Query | Cost | Index |
|-------|------|-------|
| Inbox page (30 rows) | 1 partition read, 30 rows, plus 2 batched point reads | Clustering order |
| History page (50 messages) | 1 partition read, 50 rows | Clustering order |
| Gap fill across buckets | One read per bucket spanned | Partition key |
| Membership check (cache miss) | 1 Postgres point read | Primary key |
| Fan-out state and inbox update | 1 logged batch per recipient | Partition by user |
| Dedupe claim | 1 LWT | Primary key |
