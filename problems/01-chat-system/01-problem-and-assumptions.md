# 01 — Problem Statement, Assumptions, Scope, and Decision Criteria

## 1. Problem statement

Design a chat messaging system similar to WhatsApp Web. A user sees a list of conversations (the inbox) and opens one to read its messages and send new ones. The system must:

- Fetch and render an unbounded inbox and an unbounded message history per conversation.
- Send and receive messages in real time, including when two messages cross, arrive out of order, or are sent at the same time.
- Keep working when a user is offline. Messages sent while the user was away must arrive in the background when the user reconnects, without gaps or duplicates.
- Support group conversations, including the use cases that arise there: membership changes, large groups, read receipts, and removal during an active send.

## 2. What the wireframe tells us

The attached wireframe shows a two-pane layout.

```text
+----------------------+-------------------------------------------+
| [ conversation 1 ]   | [ header: title, members/status        ]  |
| [ conversation 2 ]   |                                           |
| [ conversation 3 ]   |   message bubbles (scrollable)            |
|                      |                                           |
|                      |                                           |
|      (scrollable)    |                                           |
|                      | [ composer text input            ] [Send] |
+----------------------+-------------------------------------------+
```

Implications:

- **Left pane (inbox).** A vertical, long, sorted list. Each item shows a title, a preview, and unread state. The list is sorted by most recent activity and must be paginated or virtualized.
- **Right pane (thread).** A header, a scrollable thread with bubbles, and a pinned composer. The thread scrolls backwards through history (reverse infinite scroll). New messages append at the bottom.
- **Two independent scroll regions.** Each has its own pagination and its own loading state.
- **Selection.** The active conversation is UI state, not server state. Changing it triggers a history fetch, not a new inbox fetch.

The design does not depend on this layout. The backend serves data, and the client decides how to render it. The wireframe is used to ground the client requirements in [12](12-frontend-design.md).

## 3. Assumptions

| ID | Assumption | Why it matters |
|----|------------|----------------|
| A1 | v1 supports text messages only. Body is at most 4,000 characters. | Media, reactions, edits, deletes, and replies are extensions in [15](15-extensions-and-roadmap.md). The data model leaves room for them (`type` column, `deleted` flag). |
| A2 | Conversations are either `direct` (2 members) or `group`. A group is "small" at up to 256 members and "large" up to 100,000. | The fan-out strategy changes at the small/large boundary ([08](08-group-chat.md)). |
| A3 | Infinite conversations per user and infinite messages per conversation. | Forces paginated reads, bounded partitions, and retention thinking. No design step may scan a whole conversation or inbox. |
| A4 | A user can have several devices. Each device has its own connection, cursor, and outbox. | Read and delivery state, sync cursors, and echo-to-own-devices all depend on this. |
| A5 | The primary client is a React web app with IndexedDB as local persistence. Native clients follow the same wire protocol. | Drives local storage, outbox, and sync design. |
| A6 | A client may be offline for hours or days. The server keeps the per-user event log for 7 days. Older clients perform a full resync. | Sets the sync retention window and the resync procedure. |
| A7 | Each conversation has a home region. Replication is across availability zones in that region. Active-active multi-region is an extension. | Keeps sequencing single-region per conversation, which keeps ordering simple. |
| A8 | Messages are readable by the server (no end-to-end encryption in v1). | E2EE changes preview generation, search, and group key management. Discussed in [14](14-reliability-security-observability.md) and [15](15-extensions-and-roadmap.md). |
| A9 | Client clocks are untrusted. The server's clock is used for display timestamps. | Ordering must never depend on clocks. |
| A10 | Authentication is provided by an existing identity service that issues short-lived JWTs. | Out of scope to design. We define how the WebSocket authenticates. |
| A11 | Push notifications for offline users go through APNs and FCM via a separate push service. | Outside the chat core. Only the event that triggers a push is designed here. |
| A12 | Delivery and read receipts are in scope. Typing indicators are ephemeral and best-effort. Presence is limited to "online" and "last seen". | Receipts use cursors (cheap). Typing and presence are never stored. |
| A13 | Message content is not searchable in v1. | Search would be an async indexer off the message log. See [15](15-extensions-and-roadmap.md). |
| A14 | Eventual consistency is acceptable for inbox previews, unread counts, and group metadata views. Message ordering and the durability of acknowledged messages must be strict. | This split is the basis of the consistency model in [06](06-ordering-and-consistency.md). |
| A15 | Peak traffic is about 3x the daily average. | Used for capacity planning in [02](02-requirements.md). |

## 4. Out of scope (v1)

- Media upload and rendering (images, video, voice, documents)
- Message edits, deletes ("delete for everyone"), reactions, replies, threads, forwarding
- End-to-end encryption and key management
- Full-text search
- Broadcast channels with millions of followers
- Voice and video calls (signaling and media)
- Multi-region active-active writes
- Contacts and identity management
- Spam and abuse ML (hooks are mentioned in [14](14-reliability-security-observability.md))

## 5. Decision criteria

Every option in later documents is judged against these criteria. Each ADR states which criteria decided it.

| ID | Criterion | Meaning in practice |
|----|-----------|---------------------|
| C1 | Correctness | A total order per conversation. No acknowledged message is lost. No duplicate is displayed. |
| C2 | Offline-first | No data loss across offline periods. Catch-up is deterministic and bounded. |
| C3 | Scalability | Horizontal scaling by conversation and by user. No unbounded partitions. No hot global keys. |
| C4 | Latency | Sender ack and live delivery meet the targets in [02](02-requirements.md). |
| C5 | Write amplification | The cost of a group message grows predictably with group size. Large groups are not fanned out per member. |
| C6 | Operational simplicity | Well-known technology. Fewer moving parts than the requirements force. |
| C7 | Client complexity | The React client can be built, tested, and reasoned about. |
| C8 | Evolvability | Media, edits, and E2EE can be added without rewriting the message path. |

## 6. Non-goals and principles

- **Server-assigned truth.** The server is the single source of truth for order, membership, and what was delivered. Clients are caches with an outbox.
- **Live push is an optimization.** Durability comes from storage and the sync log. A dropped WebSocket frame must never lose a message.
- **Bounded work per request.** Every read is paginated. Every fan-out is batched. Every partition has a size estimate.
- **Explicit failure semantics.** Each operation documents what the caller sees on timeout, on retry, and after a failover.
