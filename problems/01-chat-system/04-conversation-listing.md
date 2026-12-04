# 04 — Conversation Listing (Inbox)

Covers FR-C1 and FR-C2. The left pane of the wireframe: a long, sorted list, each item with a title, a preview, and an unread indicator.

## 1. Requirements recap

- Sorted by most recent activity, newest first.
- Unbounded length. A user with 5,000 conversations must not load 5,000 rows to show the first screen.
- Each item shows: title, avatar, last-message preview, timestamp, unread count, muted or pinned state.
- Updates arrive live: a new message moves a conversation to the top and updates its preview and badge.
- Works from cache on cold start, before the network responds.

## 2. Data needed for one inbox row

| Field | Source of truth | Freshness requirement |
|-------|-----------------|-----------------------|
| `conversation_id`, `type` | Postgres `conversations` | Immutable (type) |
| `title`, `avatar_url` | Postgres `conversations` (cached in Redis) | Seconds |
| `sort_ts` | ScyllaDB `user_conversation_state` | Updated synchronously by fan-out |
| `preview` | ScyllaDB `inbox_by_user` (denormalized) | Updated synchronously by fan-out |
| `last_seq`, `last_read_seq` | ScyllaDB `user_conversation_state` | Updated synchronously |
| `unread_count` | Derived: `max(0, last_seq − last_read_seq)` (approximate, see §5.3) | Eventual, within 5 s |
| `muted`, `pinned`, `archived` | ScyllaDB `user_conversation_state` | Synchronous on user action |
| Member count, other member's name for direct chats | Postgres (cached) | Eventual |

The inbox row is therefore a join of a per-user row (ScyllaDB) and a per-conversation metadata record (Redis, backed by Postgres). The per-user row is written by fan-out, not computed at read time.

## 3. Storage layout (summary)

Full DDL is in [11](11-database-design.md) and `schema/cassandra.cql`.

- `inbox_by_user` — partition key `user_id`, clustering `(sort_ts DESC, conversation_id)`. This is the sorted list. Its only job is ordering and keyset pagination.
- `user_conversation_state` — partition key `user_id`, clustering `conversation_id`. This holds mutable per-user state: `sort_ts`, `last_seq`, `last_read_seq`, `muted`, `pinned`, `archived`, and a monotonic `state_version`.

Keeping the sorted index and the mutable state in separate tables is intentional. Updating a sort key in place is not possible in Cassandra, so each reorder is "delete the old `inbox_by_user` row and insert the new one" in one single-partition logged batch. The state row is updated in the same batch.

## 4. Fetching: keyset pagination

Offset pagination is wrong here. Inserts into the middle of the list would shift every page. The inbox is paginated by the sort key itself.

### 4.1 API

```http
GET /v1/conversations?limit=30&cursor=eyJzIjoiMjAyNi0xMi0wNFQxMDo0OTowMFoiLCJjIjoiOWYyLi4uIn0
```

The cursor is opaque to the client. Internally it encodes the last `(sort_ts, conversation_id)` returned. The server clamps `limit` to 100.

### 4.2 Query

```cql
SELECT conversation_id, sort_ts, preview, last_seq
FROM inbox_by_user
WHERE user_id = ?
  AND (sort_ts, conversation_id) < (?, ?)
LIMIT 31;
```

Fetching `limit + 1` rows tells the server whether there is a next page without a second query.

### 4.3 Server assembly

```text
1. Run the inbox query (1 partition, bounded rows).
2. Collect conversation_ids. Batch-get metadata from Redis (MGET).
   Misses are fetched from Postgres in one IN query, then written back to Redis.
3. Batch-get user_conversation_state for the same ids (muted, pinned, last_read_seq).
4. Compute unread_count = max(0, last_seq − last_read_seq).
5. For direct chats, resolve the other member's display name from the user cache.
6. Return items and next_cursor.
```

Expected cost: three batched reads and one Redis round trip on a warm cache. The p99 target is 300 ms cold and 50 ms warm (NFR-4).

### 4.4 Pinned conversations

Pinned conversations are shown first, outside the keyset order. They are fetched from `user_conversation_state` with a secondary index (or a small dedicated table `pinned_by_user`, partition `user_id`, which is bounded by the user's own choices). Pinned items are returned on the first page only.

### 4.5 Archived conversations

Archived conversations live in a separate partition (`archived_inbox_by_user`) so they do not sit in the main list. Moving a conversation to or from archive is the same batch operation as a reorder.

## 5. Live updates

### 5.1 What changes the inbox

| Event | Effect on inbox |
|-------|-----------------|
| New message in a conversation | Row moves to the top. Preview, `last_seq`, and unread count change. |
| Read cursor advanced (on this device or another) | Unread count changes. Row does not move. |
| Membership changed (added, removed, left) | Row appears, or disappears. Member count changes. |
| Title or avatar changed | Title updates in place. Row does not move. |
| Muted, pinned, archived by user | State change. Pinned moves the row out of the sorted section. |

### 5.2 Delivery

Fan-out writes the inbox change to ScyllaDB and sends a `conversation_update` frame over the socket for online devices. The frame contains the full inbox row for that conversation, not a diff. Full rows are idempotent and order-independent, which makes them safe to apply in any order.

Versioning: each row carries `state_version`. The client keeps the highest version it has seen per conversation and ignores older frames. This makes the client correct when a REST page and a live frame race each other.

### 5.3 Unread counts

The approximate formula `last_seq − last_read_seq` is exact when seq values are contiguous. Gaps exist, because a sequencer crash wastes at most one block (see [06](06-ordering-and-consistency.md) §3.4). The overcount is bounded by the block size (100) per crash and is rare. The reconciler corrects it by counting message rows for conversations where the counter was touched recently. Badges are approximate by design (A14).

## 6. Client rendering

The wireframe's left pane is a single virtualized list.

### 6.1 Cold start

```mermaid
sequenceDiagram
  participant UI as Inbox UI
  participant DB as IndexedDB
  participant API as Sync/Inbox API
  UI->>DB: read cached inbox rows (top 50)
  DB-->>UI: rows (paint immediately, mark stale)
  UI->>API: GET /v1/conversations?limit=30
  API-->>UI: first page (fresh)
  UI->>DB: upsert rows by conversation_id (state_version wins)
  UI->>UI: reconcile list, keep scroll position
```

Stale-while-revalidate: the list paints from IndexedDB within one frame. The network response reconciles it. A row removed on the server is removed from the list only after a successful full refresh, never because a single page omitted it.

### 6.2 Data structure

```ts
// Normalized store (see 09 for the full model)
type InboxItem = {
  conversationId: string;
  type: 'direct' | 'group';
  title: string;
  avatarUrl?: string;
  preview?: string;
  sortTs: string;         // ISO-8601, server time
  lastSeq: number;
  lastReadSeq: number;
  unreadCount: number;    // derived in selector, not stored
  muted: boolean;
  pinned: boolean;
  stateVersion: number;
};

// Ordered view: array of ids, not of objects
type InboxOrder = { ids: string[]; hasMoreBefore: boolean; nextCursor?: string };
```

The order is stored as an array of ids. Items live in a map keyed by id. A live update changes the map entry and moves the id in the order array. Only the affected row re-renders.

### 6.3 Virtualization

- Rows have a fixed or measured height, so the list is virtualized (TanStack Virtual or react-window).
- Only about 20 rows are mounted at once, regardless of list length.
- Rows are memoized by `conversationId` and a selector that reads only that row, so a message in conversation A does not re-render row B.
- The list keeps up to 300 items in memory. Older items are evicted and re-fetched on demand.

### 6.4 Infinite scroll

When the user scrolls within two screens of the end, the client requests the next page with the stored cursor. Requests are deduplicated: a second scroll event while a page is in flight is ignored. The page is appended to the order array, never replacing items already present.

### 6.5 Ordering rule for merges

When a REST page and a socket update both contain the same conversation:

1. Keep the item with the higher `stateVersion`.
2. If the versions are equal, the content is identical by definition. Keep either.
3. Recompute its position from `sortTs`. Never trust the array index of an incoming page for order.

This rule is deterministic and independent of arrival order.

## 7. Edge cases

| Case | Handling |
|------|----------|
| Conversation with no messages | Created with `sort_ts = created_at`. Preview is "No messages yet" in the UI. |
| Two conversations with identical `sort_ts` | Tie-broken by `conversation_id` in the clustering key. Order is stable across pages. |
| User leaves a group | State row kept with `archived = true` and `left = true`. Removed from the main inbox. History stays readable (see [08](08-group-chat.md)). |
| User is removed from a group while the inbox is open | Membership event removes the row. If it is the open conversation, the thread shows a "You are no longer a member" banner and the composer is disabled. |
| Very active group (many messages per second) | Fan-out updates the inbox row at most once per second per user per conversation, coalescing bursts. The `last_seq` and `preview` reflect the latest value at that moment. Ordering is still correct because it is determined by `sort_ts`, which takes the latest value. |
| Time skew between devices | Irrelevant. Inbox order uses server time written by the sequencer's commit. |
| Duplicate live updates after reconnect | Idempotent by `state_version`. |
| Inbox of a user with 10,000 conversations | Only the first pages are fetched. Search and filters are extensions. Memory is bounded by the 300-item window. |

## 8. Large groups and the inbox

A large group (above 256 members) does not write an inbox update to every member on each message ([08](08-group-chat.md) §3). Instead:

- The `preview` and `sort_ts` for large groups are refreshed by a throttled job, at most once every 30 seconds per conversation, which writes to all members' rows in batches.
- Members who are online and have the conversation open get live updates through the conversation topic, not through their inbox row.

The trade-off is a small amount of inbox staleness for large groups in exchange for not writing 100,000 rows per message. This is acceptable under A14.

## 9. Performance budget

| Operation | Budget |
|-----------|--------|
| Paint cached inbox on cold start | One frame (16 ms) after the first JS execution |
| Fetch and reconcile first page | 300 ms p99 cold |
| Apply a live `conversation_update` | Under 1 ms of main-thread work, batched per animation frame |
| Scroll 10,000 items | 60 fps on a mid-range device |
