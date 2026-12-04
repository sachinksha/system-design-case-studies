# ADR-0001: Server-assigned per-conversation sequence numbers via leased blocks

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Chat system design review
- **Related:** [06 Ordering and consistency](../06-ordering-and-consistency.md), [09 Low-level design](../09-low-level-design.md) §1.4

## Context

Every device must display messages in the same order within a conversation. Clients can be offline, messages cross in flight, and users send at the same moment. The ordering key must be something the system can trust, unique per conversation, and cheap to assign at a rate of about 70,000 messages per second overall, with bursts in large groups.

Criteria applied: C1 correctness, C2 offline-first, C3 scalability, C5 write amplification, C6 operational simplicity.

## Decision

Assign `seq` on the server, per conversation, from a monotonically increasing counter owned by a sequencer shard. The counter is advanced in memory and persisted in blocks: the owner leases a block of 100 numbers by a compare-and-set on `conversations.seq_block_end`, fenced by the shard's epoch. Gaps are allowed and never relied on for correctness.

Ordering is by `seq` only. Client timestamps are never used for ordering. Server timestamps are display metadata.

## Options considered

| Option | Result |
|--------|--------|
| Client timestamp | Rejected. Untrusted clocks. No agreement across devices. Violates C1. |
| Lamport clock per conversation | Rejected. Causal, but the total order needs a tie-break that is the actual problem. Client complexity. |
| Hybrid logical clock assigned by server | Rejected for ordering. Unique positions are not guaranteed without a single assigner. Kept for display timestamps. |
| Global Snowflake IDs as order | Rejected. Not causal across generators. Clock skew. Good for `message_id` only. |
| Per-message row counter in Postgres (`UPDATE ... RETURNING`) | Simple and gap-free, but a single hot row per conversation caps throughput near 1–2k/s. Kept as the fallback if the sequencer proves too complex. |
| Per-message counter in Redis (`INCR`) | Fast, but not durable without careful recovery, and it adds a dependency to the critical path. Rejected as the source of truth. |
| **Sequencer shards with leased blocks (chosen)** | In-memory allocation with one durable write per 100 messages. Fenced failover. |

## Consequences

Positive:

- Total order per conversation. Clients need only insert by `seq`.
- Allocation is in memory, so the sequencer is not a per-message database bottleneck.
- Failover is well defined: a fenced epoch and a failover wait.
- Gaps are bounded (at most 99 per owner crash) and harmless.

Negative and accepted:

- A sequencer owner is stateful. Shard ownership, leases, and drains must be operated carefully ([14](../14-reliability-security-observability.md)).
- Failover causes a few seconds of retryable errors for the shards involved.
- Unread counts and "message count" can be slightly high after crashes. Badges are approximate by design.
- Clients must treat `seq` as ordering only, never as a count.

## Invariants that must hold (and are checked)

1. No two committed messages in a conversation share a `seq`.
2. For committed messages in a conversation, `seq` order matches the order of commit by the owner.
3. A new owner serves a shard only after the previous owner's lease and in-flight writes have expired.
4. No allocation succeeds under a stale epoch.

Invariants 1 and 4 are checked with TLA+ models. Invariants 1 to 3 are checked continuously in production (see [14](../14-reliability-security-observability.md) §4).

## Revisit when

- A single conversation exceeds about 5,000 messages per second sustained, which would make the lease block size a bottleneck.
- Multi-region active-active (E12) is adopted, which adds an epoch per home region.
- End-to-end encryption (E10) changes what the sequencer may read. The decision stands, because the sequencer never needed the body.
