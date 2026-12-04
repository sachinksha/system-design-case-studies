// Chat system: ScyllaDB / Cassandra schema (messages, dedupe, user events, inbox, user state)
// Target: ScyllaDB 5.x or Cassandra 4.x.  Apply to a test cluster:  cqlsh -f schema/cassandra.cql
// Partition-size estimates and access patterns: see 11-database-design.md section 3.

CREATE KEYSPACE IF NOT EXISTS chat
  WITH replication = {'class': 'NetworkTopologyStrategy', 'dc1': 3}
  AND durable_writes = true;

USE chat;

// ---------------------------------------------------------------------------
// Messages
// Partition: (conversation_id, bucket) where bucket = floor(seq / 5000)
// Clustering: seq DESC, so the latest page is the first rows of the partition.
// ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS messages_by_conversation (
    conversation_id     uuid,
    bucket              int,            -- floor(seq / 5000), computed by the application
    seq                 bigint,
    message_id          blob,           -- 16-byte ULID, server-assigned at commit
    sender_id           uuid,
    sender_device_id    uuid,
    client_msg_id       blob,           -- 16-byte ULID, client-generated
    type                text,           -- 'text' | 'system' (extensions add more)
    body                text,           -- up to 4000 characters (UTF-8, NFC)
    server_ts           timestamp,
    membership_version  bigint,
    system_event_id     uuid,           -- set for system messages (idempotency key)
    deleted             boolean,        -- tombstone flag (extension E3)
    PRIMARY KEY ((conversation_id, bucket), seq)
) WITH CLUSTERING ORDER BY (seq DESC)
  AND compaction = {'class': 'LeveledCompactionStrategy'}
  AND comment = 'Committed messages. Immutable ordering fields; content may change via extensions.';

// Lookup by message_id (references, replies, debugging). Written with each message.
CREATE TABLE IF NOT EXISTS message_by_id (
    message_id       blob PRIMARY KEY,
    conversation_id  uuid,
    seq              bigint,
    sender_id        uuid,
    server_ts        timestamp
);

// ---------------------------------------------------------------------------
// Client message dedupe (idempotent sends)
// Partition: sender_id. Claimed with IF NOT EXISTS; marked committed with IF status = 'pending'.
// The full message is stored so that a retry can complete a crashed insert with the same seq.
// TTL: 7 days (exceeds the 72-hour outbox window on clients).
// ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS client_msg_dedupe (
    sender_id        uuid,
    client_msg_id    blob,
    status           text,           -- 'pending' | 'committed'
    message_id       blob,
    conversation_id  uuid,
    seq              bigint,
    bucket           int,
    server_ts        timestamp,
    membership_version bigint,
    type             text,
    body             text,
    sender_device_id uuid,
    PRIMARY KEY (sender_id, client_msg_id)
) WITH default_time_to_live = 604800
  AND compaction = {'class': 'LeveledCompactionStrategy'};

// ---------------------------------------------------------------------------
// Per-user event log (offline catch-up)
// Partition: user_id. Clustering: user_seq ASC, so sync reads a contiguous range.
// Hints only; full messages are read from messages_by_conversation.
// TTL: 7 days. Older cursors trigger a full resync.
// ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS user_events (
    user_id          uuid,
    user_seq         bigint,
    event_type       text,           -- 'message' | 'membership' | 'conversation' | 'receipt'
    conversation_id  uuid,
    seq_hint         bigint,         -- for 'message'
    version_hint     bigint,         -- for 'membership' and 'conversation'
    last_read_seq    bigint,         -- for 'receipt'
    created_at       timestamp,
    PRIMARY KEY (user_id, user_seq)
) WITH CLUSTERING ORDER BY (user_seq ASC)
  AND default_time_to_live = 604800
  AND compaction = {'class': 'TimeWindowCompactionStrategy',
                    'compaction_window_unit': 'HOURS',
                    'compaction_window_size': 6};

// ---------------------------------------------------------------------------
// Inbox (sorted index of a user's conversations)
// Partition: user_id. Clustering: sort_ts DESC, conversation_id.
// A reorder is a logged batch: delete old row + insert new row in the same partition.
// ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS inbox_by_user (
    user_id          uuid,
    sort_ts          timestamp,
    conversation_id  uuid,
    preview_sender_id uuid,
    preview          text,           -- truncated to 200 characters
    last_seq         bigint,
    PRIMARY KEY (user_id, sort_ts, conversation_id)
) WITH CLUSTERING ORDER BY (sort_ts DESC, conversation_id ASC)
  AND compaction = {'class': 'LeveledCompactionStrategy'};

// ---------------------------------------------------------------------------
// Per-user conversation state (mutable; the source for inbox row moves)
// Partition: user_id. Clustering: conversation_id.
// state_version is monotonic; writers use it to ignore stale updates.
// ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS user_conversation_state (
    user_id              uuid,
    conversation_id      uuid,
    sort_ts              timestamp,
    last_seq             bigint,
    last_read_seq        bigint,
    last_delivered_seq   bigint,
    muted                boolean,
    pinned               boolean,
    archived             boolean,
    is_left              boolean,
    state_version        bigint,
    PRIMARY KEY (user_id, conversation_id)
) WITH compaction = {'class': 'LeveledCompactionStrategy'};

// ---------------------------------------------------------------------------
// Example statements (documentation; run by the application with prepared statements)
// ---------------------------------------------------------------------------

// Latest page of a conversation (first partition, newest first)
// SELECT seq, message_id, sender_id, body, server_ts, membership_version, type
//   FROM messages_by_conversation
//  WHERE conversation_id = ? AND bucket = ? LIMIT 50;

// Backwards page from a known seq (may need the previous bucket when results run out)
// SELECT ... FROM messages_by_conversation
//  WHERE conversation_id = ? AND bucket = ? AND seq < ? LIMIT 50;

// Forward fill after a watermark (one query per bucket spanned)
// SELECT ... FROM messages_by_conversation
//  WHERE conversation_id = ? AND bucket = ? AND seq > ? LIMIT 200;

// Dedupe claim (lightweight transaction)
// INSERT INTO client_msg_dedupe (sender_id, client_msg_id, status, message_id, conversation_id,
//                                seq, bucket, server_ts, membership_version, type, body, sender_device_id)
// VALUES (?, ?, 'pending', ?, ?, ?, ?, ?, ?, ?, ?, ?) IF NOT EXISTS;

// Mark committed (lightweight transaction, only moves forward)
// UPDATE client_msg_dedupe SET status = 'committed'
//  WHERE sender_id = ? AND client_msg_id = ? IF status = 'pending';

// Sync: events after a cursor (lookback applied by the application)
// SELECT user_seq, event_type, conversation_id, seq_hint, version_hint, last_read_seq
//   FROM user_events WHERE user_id = ? AND user_seq > ? LIMIT 501;

// Inbox page (keyset pagination on the clustering key)
// SELECT conversation_id, sort_ts, preview, last_seq FROM inbox_by_user
//  WHERE user_id = ? AND (sort_ts, conversation_id) < (?, ?) LIMIT 31;

// Inbox move (single-partition logged batch)
// BEGIN BATCH
//   DELETE FROM inbox_by_user WHERE user_id = ? AND sort_ts = ? AND conversation_id = ?;
//   INSERT INTO inbox_by_user (user_id, sort_ts, conversation_id, preview_sender_id, preview, last_seq)
//     VALUES (?, ?, ?, ?, ?, ?);
//   INSERT INTO user_conversation_state (user_id, conversation_id, sort_ts, last_seq, state_version)
//     VALUES (?, ?, ?, ?, ?);
// APPLY BATCH;
