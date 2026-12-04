-- Chat system: PostgreSQL schema (metadata, membership, sequencing leases)
-- Target: PostgreSQL 15+.  Messages and inbox live in ScyllaDB/Cassandra (see cassandra.cql).
-- Apply to an empty test database:  psql -f schema/postgres.sql

BEGIN;

-- ---------------------------------------------------------------------------
-- Users and devices
-- ---------------------------------------------------------------------------

CREATE TABLE users (
    user_id       uuid PRIMARY KEY,
    display_name  text        NOT NULL,
    avatar_url    text,
    created_at    timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE devices (
    device_id     uuid PRIMARY KEY,
    user_id       uuid        NOT NULL REFERENCES users (user_id),
    platform      text        NOT NULL CHECK (platform IN ('web', 'ios', 'android', 'desktop')),
    push_token    text,                              -- encrypted at rest by the application
    created_at    timestamptz NOT NULL DEFAULT now(),
    last_seen_at  timestamptz NOT NULL DEFAULT now(),
    revoked_at    timestamptz
);

CREATE INDEX devices_user_idx ON devices (user_id) WHERE revoked_at IS NULL;

-- ---------------------------------------------------------------------------
-- Sequencer shards (ownership and fencing)
-- ---------------------------------------------------------------------------

CREATE TABLE seq_shards (
    shard_id          int PRIMARY KEY CHECK (shard_id BETWEEN 0 AND 1023),
    owner_instance    text,
    epoch             bigint      NOT NULL DEFAULT 0,
    lease_expires_at  timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------------
-- Conversations
-- ---------------------------------------------------------------------------

CREATE TABLE conversations (
    conversation_id  uuid PRIMARY KEY,
    type             text        NOT NULL CHECK (type IN ('direct', 'group')),
    -- Natural key for direct chats: 'least_uid:greatest_uid'. NULL for groups.
    direct_key       text UNIQUE,
    title            text,
    avatar_url       text,
    description      text,
    posting_policy   text        NOT NULL DEFAULT 'all_members'
                                  CHECK (posting_policy IN ('all_members', 'admins_only')),
    history_policy   text        NOT NULL DEFAULT 'from_join'
                                  CHECK (history_policy IN ('from_join', 'full')),
    created_by       uuid        REFERENCES users (user_id),
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now(),
    -- Metadata optimistic concurrency (If-Match)
    version          bigint      NOT NULL DEFAULT 0,
    -- Membership version: incremented on every membership change
    members_version  bigint      NOT NULL DEFAULT 0,
    member_count     int         NOT NULL DEFAULT 0,
    -- Sequencer: authoritative block reservation and owning shard
    seq_shard_id     int         NOT NULL CHECK (seq_shard_id BETWEEN 0 AND 1023),
    seq_block_end    bigint      NOT NULL DEFAULT 0,
    -- Best-effort watermark for UI and metadata only (never used for correctness)
    last_seq_hint    bigint      NOT NULL DEFAULT 0,
    deleted_at       timestamptz,
    CHECK (
        (type = 'direct' AND direct_key IS NOT NULL) OR
        (type = 'group'  AND direct_key IS NULL)
    )
);

CREATE INDEX conversations_shard_idx ON conversations (seq_shard_id);

-- ---------------------------------------------------------------------------
-- Membership (source of truth)
-- ---------------------------------------------------------------------------

CREATE TABLE conversation_members (
    conversation_id  uuid        NOT NULL REFERENCES conversations (conversation_id),
    user_id          uuid        NOT NULL REFERENCES users (user_id),
    role             text        NOT NULL DEFAULT 'member'
                                  CHECK (role IN ('owner', 'admin', 'member')),
    joined_at        timestamptz NOT NULL DEFAULT now(),
    -- Visibility boundaries in sequence space, set when the system message is relayed.
    -- NULL joined_at_seq means the join message has not been relayed yet (history hidden).
    joined_at_seq    bigint,
    left_at          timestamptz,
    left_at_seq      bigint,
    muted_until      timestamptz,
    PRIMARY KEY (conversation_id, user_id)
);

-- Fast lookup of a user's active memberships (membership cache miss, inbox assembly)
CREATE INDEX members_active_by_user
    ON conversation_members (user_id)
    WHERE left_at IS NULL;

-- Fast lookup of active members of a conversation (fan-out cache miss)
CREATE INDEX members_active_by_conversation
    ON conversation_members (conversation_id)
    WHERE left_at IS NULL;

-- Exactly one owner per group at a time
CREATE UNIQUE INDEX members_one_owner
    ON conversation_members (conversation_id)
    WHERE role = 'owner' AND left_at IS NULL;

-- ---------------------------------------------------------------------------
-- Membership events (ordered changes, relayed to the message sequence)
-- ---------------------------------------------------------------------------

CREATE TABLE membership_events (
    event_id         uuid        PRIMARY KEY,           -- also the idempotency key of the system message
    conversation_id  uuid        NOT NULL REFERENCES conversations (conversation_id),
    version          bigint      NOT NULL,              -- conversations.members_version after this change
    action           text        NOT NULL
                                  CHECK (action IN ('added', 'removed', 'left', 'role_changed',
                                                    'renamed', 'posting_policy_changed',
                                                    'ownership_transferred', 'created')),
    user_id          uuid,
    actor_id         uuid        NOT NULL REFERENCES users (user_id),
    payload          jsonb       NOT NULL DEFAULT '{}'::jsonb,
    created_at       timestamptz NOT NULL DEFAULT now(),
    relayed_seq      bigint,                             -- seq of the system message once relayed
    UNIQUE (conversation_id, version)
);

CREATE INDEX membership_events_unrelayed
    ON membership_events (conversation_id)
    WHERE relayed_seq IS NULL;

-- ---------------------------------------------------------------------------
-- Idempotent group creation
-- ---------------------------------------------------------------------------

CREATE TABLE create_requests (
    user_id          uuid        NOT NULL REFERENCES users (user_id),
    idempotency_key  text        NOT NULL CHECK (char_length(idempotency_key) <= 128),
    conversation_id  uuid        NOT NULL REFERENCES conversations (conversation_id),
    created_at       timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, idempotency_key)
);

-- Cleanup job deletes rows older than 24 hours.
CREATE INDEX create_requests_created_idx ON create_requests (created_at);

-- ---------------------------------------------------------------------------
-- Blocks (direct conversations)
-- ---------------------------------------------------------------------------

CREATE TABLE user_blocks (
    blocker_id  uuid        NOT NULL REFERENCES users (user_id),
    blocked_id  uuid        NOT NULL REFERENCES users (user_id),
    created_at  timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (blocker_id, blocked_id),
    CHECK (blocker_id <> blocked_id)
);

-- ---------------------------------------------------------------------------
-- Seed: the 1,024 sequencer shards (idempotent)
-- ---------------------------------------------------------------------------

INSERT INTO seq_shards (shard_id)
SELECT g FROM generate_series(0, 1023) AS g
ON CONFLICT (shard_id) DO NOTHING;

COMMIT;

-- ---------------------------------------------------------------------------
-- Reference queries (see 11-database-design.md section 2.4)
-- ---------------------------------------------------------------------------

-- Active members of a conversation
-- SELECT user_id, role, muted_until FROM conversation_members
--  WHERE conversation_id = $1 AND left_at IS NULL;

-- Allocate the next sequence block (fenced by shard epoch)
-- UPDATE conversations c SET seq_block_end = $new
--   FROM seq_shards s
--  WHERE c.conversation_id = $cid AND c.seq_block_end = $old
--    AND s.shard_id = c.seq_shard_id AND s.owner_instance = $me AND s.epoch = $epoch
--  RETURNING c.seq_block_end;

-- Claim shard ownership after lease expiry
-- UPDATE seq_shards SET owner_instance = $me, epoch = epoch + 1,
--        lease_expires_at = now() + interval '10 seconds'
--  WHERE shard_id = $s AND lease_expires_at < now()
--  RETURNING epoch;

-- Renew lease
-- UPDATE seq_shards SET lease_expires_at = now() + interval '10 seconds'
--  WHERE shard_id = $s AND owner_instance = $me AND epoch = $epoch
--  RETURNING lease_expires_at;
