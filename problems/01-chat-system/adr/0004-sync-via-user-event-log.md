# ADR-0004: Offline catch-up via a per-user event log, with live push as best effort

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Chat system design review
- **Related:** [07 Offline and sync](../07-offline-and-sync.md), [05 Messaging](../05-messaging-send-receive.md) §4

## Context

A device can be offline for days. Live frames over a WebSocket are inherently lossy: sockets drop, gateways restart, frames are dropped on overflow. The system needs a way for any device to learn, from a single cursor, everything that changed since it last synced, without scanning every conversation.

Options for the cursor:

1. A cursor per conversation per device. Correct, but a device with 5,000 conversations must check 5,000 cursors on every reconnect.
2. A global event log per user with a monotonic counter (`user_seq`). One cursor per device covers everything.
3. Replaying live frames from a Kafka topic per user. Requires long Kafka retention per user and complex consumer management.

Criteria applied: C1 correctness, C2 offline-first, C3 scalability, C6 operational simplicity.

## Decision

Maintain a per-user event log in ScyllaDB, partitioned by `user_id` and clustered by a monotonic `user_seq`. Fan-out writes one event per affected user for each message in a small conversation, and for each membership or conversation change. Events carry hints (conversation ID, latest `seq`, membership version), not full messages.

Devices sync with a cursor (`user_seq`) and fetch the actual data per conversation. The log has a 7-day TTL. A cursor older than the TTL triggers a full resync.

Live frames are an optimization. They are pushed to online devices after the durable write, and they carry full messages. A missed live frame is recovered through the log. The client also fills gaps per conversation as a second safety net.

## Options considered

| Option | Result |
|--------|--------|
| Per-conversation cursors | Rejected. Reconnect cost proportional to conversation count. |
| Global per-user log (chosen) | One cursor per device. Writes proportional to members, which is already paid for inbox updates. |
| Kafka replay per user | Rejected. Long retention per user is costly. Consumer per user does not scale. |
| Live frames only, no durable path | Rejected. Violates FR-O2 and C2. |
| Full message in the log | Rejected for size and duplication. Hints are enough, and messages live once in the message store. |

## Consequences

Positive:

- Reconnect is one request per 500 events, regardless of conversation count.
- Durability for offline devices does not depend on gateways.
- The same log serves multi-device sync: each device keeps its own cursor.
- Retention is explicit. Behavior beyond retention is defined (full resync).

Negative and accepted:

- Write amplification: one event per member per message in small conversations. Bounded by the 256 threshold ([ADR-0003](0003-hybrid-fan-out.md)).
- `user_seq` allocation is a counter per user. It is allocated before the event is written, so readers can briefly see a gap. The sync lookback (50 events) and client deduplication cover this window.
- Large groups are not in the log per message. Their members check large-group entries on reconnect.
- Devices offline longer than 7 days must do a full resync, which is more expensive. This is a deliberate trade-off against storage.

## Invariants

- `user_seq` is strictly increasing per user. Gaps are possible and tolerated.
- The client never advances its cursor past events it has not durably recorded (either applied, or scheduled for fill with a persisted record).
- A full resync sets the cursor to a server-reported value captured before the inbox read, so no event committed during the resync is skipped.

## Revisit when

- Event log writes become a bottleneck relative to the message store (current estimate: about 200,000 writes per second at peak).
- Users with very large numbers of small conversations produce sync pages that are too large to be practical.
- The 7-day window is changed by product or legal requirements.
