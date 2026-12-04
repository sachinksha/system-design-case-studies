# ADR-0003: Hybrid fan-out: write-on-fan-out for small groups, pull for large groups

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Chat system design review
- **Related:** [05 Messaging](../05-messaging-send-receive.md) §4, [08 Group chat](../08-group-chat.md) §3, [04 Conversation listing](../04-conversation-listing.md) §8

## Context

A message in a conversation with N members must reach N users. Fan-out-on-write (writing one record per member at send time) makes reads cheap and offline catch-up simple, but its cost is proportional to N. Fan-out-on-read (members fetch the conversation when they look) has no per-member write cost but makes offline catch-up, inbox ordering, and push notifications harder.

At 2.8 average recipients per message, most work is 1:1 and small groups. Groups can reach 100,000 members. A group that posts 10 messages per second at 100,000 members would require 1 million writes per second with write-on-fan-out.

Criteria applied: C2 offline-first, C4 latency, C5 write amplification, C3 scalability.

## Decision

Use a hybrid strategy with a threshold `SMALL_GROUP_MAX = 256`:

- **Small conversations (direct and groups up to 256 members):** fan-out-on-write. For each member, append a row to the user event log, update the user's conversation state, and move the inbox row. Push live frames to online devices. Enqueue push notifications for offline members.
- **Large conversations (above 256):** no per-member writes per message. Publish once to a per-conversation channel for live viewers. Inbox preview and ordering are refreshed by a throttled job (at most once every 30 seconds per conversation). Members sync large-group state by checking their large-group entries on reconnect.

The threshold is a configuration value, not a constant in code.

## Options considered

| Option | Result |
|--------|--------|
| Fan-out-on-write for all sizes | Rejected. Write amplification unbounded for large groups. |
| Fan-out-on-read for all sizes | Rejected. Offline catch-up and inbox ordering become expensive for every user. Push notification logic needs per-member state anyway. |
| Fan-out-on-write for all, with batching | Rejected. Batching amortizes overhead, not the number of writes. |
| Hybrid with threshold (chosen) | Bounded write cost for large groups. Cheap catch-up for the common case. |
| Hybrid with per-member fan-out queue for large groups | Rejected for v1. Adds a queue per large group, with state that must be managed. Reconsider if pull latency is insufficient. |

## Consequences

Positive:

- Write cost per message is bounded by 256 for the durable path.
- Large groups cost one publish per message on the live path.
- Offline catch-up for small conversations remains a single event log read.

Negative and accepted:

- Two code paths. Both must be tested, and the boundary must be tested with membership changes that cross the threshold.
- Large-group members see inbox ordering and previews with a delay of up to 30 seconds when offline or when their conversation is not open.
- A user in many large groups (for example, 200) relies on a per-user check on reconnect. Bounded by the user's group limit (1,000).
- Read receipts and "seen by" displays are restricted for large groups ([08](../08-group-chat.md) §7).

## Invariants

- The durable path for small conversations writes before the live push. A device that misses the push finds the message through sync.
- The large-group path never writes per-member events for ordinary messages. It writes per-member events only for membership changes and system messages, which are infrequent.
- A conversation's path is decided by its member count at the time of the committed message, using the membership version carried on that message.

## Revisit when

- Fan-out lag for small groups exceeds the SLO at peak, which would suggest lowering the threshold.
- Product needs large-group read receipts or per-member unread counts at scale.
- Broadcast channels (E13) become a requirement, which needs the pull path to be the default.
