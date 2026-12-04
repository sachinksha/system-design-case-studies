# 02 — Requirements, Capacity Estimates, and SLOs

## 1. Functional requirements

### Conversations (inbox and metadata)

| ID | Requirement |
|----|-------------|
| FR-C1 | A user can list their conversations, sorted by most recent activity, with paging and a preview and unread count for each. |
| FR-C2 | A user can open a conversation and see its type, title, members, and their own role. |
| FR-C3 | A user can start a direct conversation with another user. Starting it twice (including concurrently) yields the same conversation. |
| FR-C4 | A user can create a group, rename it, add and remove members, change roles, and leave. |

### Messaging

| ID | Requirement |
|----|-------------|
| FR-M1 | A user can send a text message to a conversation they belong to. The sender learns when the server has committed it. |
| FR-M2 | Every online device of every member receives new messages in real time. |
| FR-M3 | A user can load message history backwards (older messages) in pages. |
| FR-M4 | All devices show messages in the same order within a conversation. |
| FR-M5 | A sender sees their own message immediately (optimistic) and it is reconciled with the server result without visible reordering. |
| FR-M6 | Each message has a delivery state (sent, delivered) for direct chats. Group chats show aggregated counts for read and delivered. |

### Offline and sync

| ID | Requirement |
|----|-------------|
| FR-O1 | A user can compose and queue messages while offline. Queued messages are sent in order on reconnect. |
| FR-O2 | Messages received while the device was offline are delivered on reconnect with no gaps and no duplicates. |
| FR-O3 | Previously loaded conversations and messages are readable offline. |
| FR-O4 | Members who are offline receive a push notification for new messages, respecting mute settings. |
| FR-O5 | A device that has been offline longer than the retention window performs a full resync without user action. |

### Groups

| ID | Requirement |
|----|-------------|
| FR-G1 | Group membership changes are ordered with messages. Every member sees the change at the same point in the message order. |
| FR-G2 | A removed member receives no messages sent after the removal and cannot send to the group. |
| FR-G3 | A new member sees history according to the group's history policy (from join, or full). |
| FR-G4 | Groups of up to 100,000 members are supported. Message delivery does not require writing a per-member record for large groups. |

## 2. Non-functional requirements

| ID | Attribute | Target | How it is measured |
|----|-----------|--------|--------------------|
| NFR-1 | Send ack latency (sender, p99, intra-region) | < 300 ms | Histogram at Message Service and at client |
| NFR-2 | Live delivery latency (server receive to recipient socket write, p99) | < 200 ms | Trace span from Message Service commit to gateway write |
| NFR-3 | History page latency (p99, 50 messages) | < 200 ms | Server histogram |
| NFR-4 | Inbox first page latency (p99, 30 conversations) | < 300 ms cold, < 50 ms from client cache | Server histogram and client timing |
| NFR-5 | Availability of the send path | 99.95% monthly | Successful sends over attempts |
| NFR-6 | Durability of acknowledged messages | Zero loss. Replicated to a quorum in the home region before ack. | Chaos tests and audit reconciliation |
| NFR-7 | Ordering | Total order per conversation. Never violated for committed messages. | Continuous invariant checker on sampled conversations |
| NFR-8 | Scalability | Linear with added nodes for messages, gateways, and fan-out workers | Load tests at 3x peak |
| NFR-9 | Sync window | 7 days of event log retention | Configuration and alerts |
| NFR-10 | Client responsiveness | Input-to-paint for a new message under 16 ms on mid-range devices. List scroll at 60 fps with 10,000 items. | Performance budget in CI |
| NFR-11 | Security | Authenticated transport. Authorization checked on every operation. Rate limits on sends. | Security review and tests ([14](14-reliability-security-observability.md)) |
| NFR-12 | Cost | Storage cost per message bounded by retention policy. Fan-out write cost bounded by the small-group threshold. | Cost dashboards |

## 3. Capacity estimates

All numbers are estimates. The inputs are in the first column so that they can be changed.

| Quantity | Assumption or formula | Result |
|----------|-----------------------|--------|
| Daily active users | Input | 50 M |
| Messages sent per DAU per day | Input | 40 |
| Messages per day | 50 M × 40 | 2 B |
| Average send rate | 2 B / 86,400 s | ≈ 23,000 msg/s |
| Peak send rate | 3 × average (A15) | ≈ 70,000 msg/s |
| Share of messages in direct chats | Input | 70% |
| Share in groups | 100% − 70% | 30% |
| Average group size (in groups) | Input | 8 |
| Average recipients per message | 0.7 × 1 + 0.3 × 7 | ≈ 2.8 |
| Deliveries per day | 2 B × 2.8 | ≈ 5.6 B |
| Average delivery rate | 5.6 B / 86,400 s | ≈ 65,000 /s |
| Peak delivery rate | 3 × average | ≈ 200,000 /s |
| Average stored message size | Body ≈ 80 bytes, metadata ≈ 120 bytes | ≈ 200 bytes |
| Logical storage per day | 2 B × 200 B | ≈ 400 GB/day |
| Physical storage per day (RF = 3) | 400 GB × 3 | ≈ 1.2 TB/day |
| Physical storage per year | 1.2 TB × 365 | ≈ 440 TB/year (before tiering) |
| Peak concurrent devices | 50 M DAU × 60% concurrent × 1.2 devices | ≈ 36 M |
| Connections per gateway node | Input (tuned by memory and file descriptors) | 100,000 |
| Gateway nodes at peak | 36 M / 100 k | ≈ 360, plan for 450 with headroom |
| Conversations per user (average) | Input | 60 |
| Inbox state rows | 50 M × 60 | 3 B rows, ≈ 450 GB logical |
| User event log rows, 7-day retention | 5.6 B/day × 7 days | ≈ 39 B rows, ≈ 10 TB physical with RF = 3 at 80 bytes/row |
| Messages per bucket partition | 5,000 seq × 200 B | ≈ 1 MB per partition |
| Membership cache per large group | 100,000 × 16 bytes | ≈ 1.6 MB per group |

### Interpretation

- **Writes dominate.** Peak message commits (70k/s) are small compared with peak deliveries (200k/s). Fan-out, not the sequencer, is the throughput bottleneck.
- **Storage is the long-term cost.** About 440 TB per year before tiering. Retention policy and cold tiers are part of the design ([11](11-database-design.md)).
- **Connections are a memory problem.** The gateway fleet is sized by open sockets, not by throughput.
- **Partitions stay bounded.** The bucket size and the 7-day event log cap every partition at a few megabytes.

## 4. Service level objectives

| SLO | Objective | Error budget (30 days) |
|-----|-----------|------------------------|
| Send availability | 99.95% of send requests return a committed result or a retryable error within 5 s | ~22 min of failures |
| Send latency | p99 < 300 ms | 1% of requests may exceed |
| Delivery latency | p99 < 1 s end to end for online recipients | 1% may exceed |
| Sync correctness | 100% of acknowledged messages appear on every member device within the sync window | Zero tolerance. Alerts on any mismatch. |
| Inbox freshness | Preview and unread counts converge within 5 s of the commit | 0.5% may exceed |

## 5. Requirements traceability

| Requirement | Designed in |
|-------------|-------------|
| FR-C1, FR-C2 | [04](04-conversation-listing.md) |
| FR-C3, FR-C4, FR-G1 to FR-G4 | [08](08-group-chat.md) |
| FR-M1, FR-M2, FR-M6 | [05](05-messaging-send-receive.md) |
| FR-M3, FR-M4, FR-M5 | [06](06-ordering-and-consistency.md), [12](12-frontend-design.md) |
| FR-O1 to FR-O5 | [07](07-offline-and-sync.md) |
| NFR-6, NFR-7 | [06](06-ordering-and-consistency.md), [ADR-0001](adr/0001-sequence-allocation.md) |
| NFR-8 | [03](03-high-level-design.md), [ADR-0003](adr/0003-hybrid-fan-out.md) |
| NFR-11 | [14](14-reliability-security-observability.md) |
