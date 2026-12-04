# 08 — Group Chat

Covers FR-C4, FR-G1 to FR-G4, and the group parts of FR-M6. A group adds three hard problems over 1:1 chat: membership changes must be ordered with messages, fan-out cost grows with group size, and read state becomes many-to-many.

## 1. Group model

| Attribute | Value |
|-----------|-------|
| Type | `group` |
| Members | Up to 100,000. "Small" up to 256, "large" above 256. |
| Roles | `owner` (one), `admin` (many), `member` (many). Owner can transfer ownership. Admins can add, remove, and rename. Members can post and leave. |
| Posting policy | `all_members` (default) or `admins_only` (announcement groups) |
| History policy | `from_join` (default: new members see messages from their join point) or `full` |
| Metadata | Title, avatar, description, settings. Versioned by `conversations.version`. |
| Membership version | `conversations.members_version`, incremented on every membership change. Each change is a row in `membership_events`. |

### 1.1 Why a membership version

Every membership change increments `members_version` and writes a `membership_events` row with that version. Two admins who act at the same time cannot both succeed with the same version: the second change must send `If-Match` with the version it saw, and gets `412` if it is stale. This makes concurrent admin actions serializable without locking the group.

Messages record `membership_version` at commit time, which makes "who was a member when" answerable without replaying history.

## 2. Ordering membership changes with messages

Membership changes are part of the conversation's history. Each change becomes a **system message** in the sequence, such as "Ana added Ben" or "Rahul left". This gives three properties:

1. Every member sees the change at the same position relative to messages.
2. `joined_at_seq` is the `seq` of the join message, so "history from join" is a simple filter.
3. Re-sync of a timeline includes membership changes without a separate mechanism.

### 2.1 The write path for a membership change

Membership is authoritative in Postgres. System messages are in Cassandra. They are written through an outbox relay, with a deterministic key so retries never duplicate them.

```mermaid
sequenceDiagram
  participant A as Admin client
  participant CS as Conversation service
  participant PG as Postgres
  participant RL as Outbox relay
  participant MS as Message service (owner)
  participant SC as ScyllaDB
  participant KF as Kafka

  A->>CS: POST /members (If-Match: version 12)
  CS->>PG: BEGIN; check version = 12; insert member; members_version = 13; insert membership_events(event_id, version 13); COMMIT
  CS-->>A: 200 (version 13)
  CS->>KF: chat.membership.v1 (event)
  RL->>PG: read membership_events where relayed_seq is null
  RL->>MS: SystemMessage(event_id, text, conversation_id)
  MS->>MS: allocate seq; dedupe by event_id
  MS->>SC: insert system message (key from event_id)
  MS->>PG: set membership_events.relayed_seq and members.joined_at_seq
  MS->>KF: chat.messages.v1 (system message)
```

Properties:

- **Membership is committed first.** A member exists as soon as the Postgres transaction commits. The system message follows within milliseconds to seconds.
- **The relay is idempotent.** The system message key is `event_id`, which is stored in the message row. A retry that finds an existing message with the same `event_id` returns it instead of writing a second one.
- **`joined_at_seq` is set after the relay.** Until then the new member sees no history, which is harmless for a few milliseconds.
- **A failed relay is retried.** If the system message is never written, the reconciler sees `relayed_seq is null` and retries. Members still see the new membership through the membership event and the inbox.

### 2.2 Removal during an active send

This is the race from [06](06-ordering-and-consistency.md) §7:

```text
t0  Admin removes Carol (membership_version 13 -> 14). Postgres commits.
t1  Carol sends "hi" (her membership cache still says version 13, TTL not expired).
t2  Owner checks membership: cache says Carol is a member -> accepts, allocates seq 900.
t3  Membership cache invalidated (event delivered).
t4  Owner commits seq 900 with membership_version 13.
t5  System message "Admin removed Carol" is relayed at seq 901.
```

Outcome: Carol's message at 900 is visible to the group. It was sent before her removal was ordered in the sequence, so it precedes the removal in the timeline. This is consistent. A send that reaches the owner after t3 is rejected with `403 NOT_A_MEMBER`.

The product rule is "a removed member cannot post after removal is ordered", not "a removed member cannot post after the admin clicked remove". The second rule would need a stricter fence, described in [06](06-ordering-and-consistency.md) §7.1.

## 3. Fan-out strategy by group size

| Group size | Per-message work | Mechanism |
|------------|------------------|-----------|
| Direct (2) | 2 user events, 2 inbox updates, up to 2 live pushes | Fan-out-on-write |
| Small (3–256) | N user events, N inbox updates, live pushes batched by gateway | Fan-out-on-write (ADR-0003) |
| Large (257–100,000) | 1 Redis publish per message, live frames to subscribed sockets only. Inbox refreshed by throttled job. | Pull on read, push only to connected viewers |

### 3.1 Why 256 is the boundary

Fan-out-on-write costs N row writes per message. For N = 256 and a group posting 10 messages per second, that is 2,560 writes per second for one group. Above that, one hot group can dominate a fan-out partition. The threshold is configurable. It was chosen where the write cost of one group stays within a single fan-out worker's budget. The threshold is validated with load tests before launch ([ADR-0003](adr/0003-hybrid-fan-out.md)).

### 3.2 Batching by gateway

For small groups, live frames are grouped per gateway node. If 200 members are spread over 40 gateways, the fan-out makes 40 gRPC calls, each carrying the list of target device IDs for that gateway. This turns O(members) network calls into O(gateways).

### 3.3 Large group delivery

- Gateways subscribe to `conv:{id}` in Redis on behalf of sockets whose user has the conversation open (or pinned).
- A committed message is published once to the channel. Each gateway forwards it to its subscribed sockets.
- Cost: one publish per message plus one send per subscribed socket. Idle members cost nothing.
- Unsubscribed members (conversation not open) learn about new activity from the inbox refresh and sync.

## 4. Use cases

Each use case states the expected behavior and where it is solved.

### UC-G1 Create a group

- Client sends `POST /v1/conversations` with an `Idempotency-Key`, a title, and initial members.
- The Conversation service inserts the conversation and the creator as `owner`, plus the initial members. It writes a `create_requests` row keyed by `(user_id, idempotency_key)`.
- A retry with the same key returns the same conversation.
- The first system message is "A created the group". Initial members get the same `joined_at_seq` (the creation message's seq).
- Solved by: idempotency keys ([10](10-api-design.md) §2.3), relay ([§2.1](#21-the-write-path-for-a-membership-change)).

### UC-G2 Add members concurrently

- Two admins add different people at the same moment. Both send `If-Match: 12`.
- One succeeds (version 13). The other gets `412` and retries with version 13. This produces version 14.
- Result: both additions happen, each as its own membership event and system message, in order.
- Adding someone already in the group is idempotent: the request returns `200` with no new version.
- Solved by: optimistic concurrency on `members_version`, idempotent upsert on `(conversation_id, user_id)`.

### UC-G3 Remove a member during an active send

Covered in §2.2.

### UC-G4 A member leaves

- `POST /leave` marks the membership row `left_at` and `left_at_seq`, bumps the version, and relays "X left".
- The leaving member's inbox row is archived. History is still readable up to `left_at_seq`.
- The last owner cannot leave without transferring ownership. If the last admin leaves, the oldest member is promoted.

### UC-G5 Rejoin after leaving

- Re-adding a former member creates a new membership row with `joined_at_seq` set to the new join message.
- Under `from_join` policy the member does not see messages from the time they were away. Under `full` policy they see everything from the start, including the period they were out.

### UC-G6 A new member joins a busy group

- The join is a system message at seq S. Messages before S are invisible to the new member under `from_join`.
- A message committed at seq S−1 that is still being fanned out at the moment of the join: the fan-out reads the membership snapshot at the time of the message (`membership_version` on the message), so the new member does not receive it live. The sync filter (`seq ≥ joined_at_seq`) keeps it out of their history too.
- Solved by: `membership_version` on messages, `joined_at_seq` filter on history and sync.

### UC-G7 Admin renames the group while others are typing

- Rename is a metadata update with `If-Match`. The rename is a system message: "A renamed the group to X".
- Typing indicators are unaffected. Inbox titles update through the `conversation_update` frame.
- Stale clients with an old title get `412` if they try to rename without the latest version. They show the new title on the next sync.

### UC-G8 Announcement-only group

- `posting_policy = admins_only`. The Message service checks the sender's role in the membership cache before commit.
- Non-admin sends return `403 POSTING_NOT_ALLOWED`. The rejection is not retried.
- The policy change is itself a system message.

### UC-G9 Read receipts in a group

- Each member's read cursor is stored per `(user, conversation)`, as in 1:1 chat.
- For small groups, the sender's UI shows "Seen by N" and the list of readers on tap. Reading each member's cursor is at most 256 point reads, batched and cached for 5 seconds.
- For large groups, no per-message read counts are shown. The UI shows only "N members have read up to here" on demand, computed from a sampled set, or not at all. This keeps reads O(1) per view.
- Solved by: cursor model ([05](05-messaging-send-receive.md) §6), tiered read display.

### UC-G10 Muted groups and per-member notifications

- `muted_until` is stored per membership. Fan-out skips push jobs for muted members but still writes user events and inbox state, so unread counts remain correct.
- Mute is per user, not per group, so muting does not change what other members receive.

### UC-G11 Mentions

- A mention is a parsed token in the message body (`@user_id`). It is stored as a list of mentioned IDs on the message.
- Fan-out treats a mention as a higher-priority push for the mentioned user, even when the group is muted.
- Mentions are not in v1 scope for the UI. The data model reserves `mentions` as a list.

### UC-G12 Member removed while offline

- The removal is an event in the user event log for that member.
- On sync, the client sees the membership event, removes the conversation from its inbox, and keeps the history in its local cache as read-only for a while (until the cache is cleaned).
- Messages committed after the removal are not sent to the removed member, because the fan-out uses the current membership.

### UC-G13 Very large group with a fast-moving admin

- A 50,000-member group where an admin posts 20 messages a second. Each message is one Redis publish. Connected viewers receive live frames. The inbox is refreshed every 30 seconds.
- Protection: per-conversation rate limit on sends (for example, 50 per second for large groups) so a single conversation cannot exhaust the sequencer shard.

### UC-G14 Group deletion and archival

- Deletion is soft: the conversation gets `deleted_at` and a system message. Members see it removed from their inbox. History is retained per the retention policy.
- A hard purge is an offline job that removes messages and membership rows.

### UC-G15 Ownership transfer

- Owner transfers ownership in one request. Both changes (old owner becomes admin, new owner becomes owner) are one membership transaction with a single version bump.

### UC-G16 Group with thousands of simultaneous joins (invite link)

- An invite link creates a join request per user. Requests are rate-limited per group and written as membership changes. Each join is one membership event. Burst joins produce a burst of system messages. Under load, the system collapses joins into a single "N people joined" system message within a 2-second window. This keeps the sequence from being flooded with join messages.

## 5. Membership and authorization

| Operation | Allowed roles |
|-----------|---------------|
| Send message | Any member (or admins, if `admins_only`) |
| Add or remove member | Owner, admin |
| Remove an admin | Owner |
| Change role to admin | Owner |
| Rename group, change settings | Owner, admin |
| Transfer ownership | Owner |
| Leave | Any member |
| Read history | Any member, within `joined_at_seq` (and `left_at_seq` after leaving) |

Authorization is checked in the Conversation service (membership changes) and in the Message service (sends and history reads). Both use the same membership cache.

## 6. Limits

| Limit | Value | Reason |
|-------|-------|--------|
| Members per group | 100,000 | Bounds membership cache size and fan-out (large-group path) |
| Admins per group | 500 | Bounds role checks and UI lists |
| Sends per second per large group | 50 | Protects the sequencer shard |
| Membership changes per minute per group | 600 | Protects the membership version and system message volume |
| Invite link joins per minute per group | 300 | Collapses bursts |
| Groups per user | 1,000 | Bounds inbox size and sync volume |

## 7. Read-state display rules

| Group size | Sender sees own message as | Reader count shown |
|------------|----------------------------|--------------------|
| 2 (direct) | sent / delivered / read | Single status |
| 3–256 | sent / delivered to N / read by N | Count, tap for list |
| 257+ | sent / delivered | Counts are not shown per message |

## 8. End-to-end encryption note

E2EE is out of scope in v1 ([15](15-extensions-and-roadmap.md)). It matters here because membership changes would also require key rotation. The group key must be re-shared to remaining members and withheld from removed members. The system message stays the ordering anchor, but the key exchange becomes part of the membership transaction. Designing for it now means keeping the membership change path as one place where all side effects happen.
