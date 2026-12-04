# ADR-0002: Message storage in ScyllaDB/Cassandra with bucketed partitions

- **Status:** Accepted
- **Date:** 2026-12-04
- **Deciders:** Chat system design review
- **Related:** [11 Database design](../11-database-design.md), [05 Messaging](../05-messaging-send-receive.md) §3

## Context

Messages arrive at about 70,000 per second at peak and accumulate to about 440 TB per year before tiering. Reads are almost always the latest page or a page backwards from a known position in one conversation. Conversations are unbounded in length, so a single partition per conversation would grow without limit. The store must scale linearly, tolerate node loss without losing acknowledged writes, and support a lightweight compare-and-set for idempotent claims.

Criteria applied: C3 scalability, C1 correctness, C5 write amplification, C6 operational simplicity.

## Decision

Store messages in ScyllaDB (or Cassandra), in a table partitioned by `(conversation_id, bucket)`, where `bucket = floor(seq / 5000)`, and clustered by `seq DESC`. Writes use `LOCAL_QUORUM`. Idempotent claims for `(sender_id, client_msg_id)` use lightweight transactions on a separate table.

Message metadata that is not needed for ordering (edits, reactions, receipts) lives in other tables, so the message partition stays small and append-only.

## Options considered

| Option | Result |
|--------|--------|
| PostgreSQL, partitioned by conversation | Rejected as the message store. Write rate and volume at this scale need heavy partitioning and operational work. Good for metadata (ADR context in [11](../11-database-design.md) §1). |
| Single partition per conversation | Rejected. Unbounded partitions. Hot partitions for large groups. |
| Partition by time (day or month) | Rejected. A large group produces huge partitions per day, while a quiet group produces tiny ones. Sequence-based buckets give uniform size. |
| DynamoDB | Viable. Rejected for v1 on cost at this write volume, portability concerns, and because the clustering order and bucket model map directly to Scylla. Revisit if the team is AWS-only. |
| HBase | Viable. Rejected on operational cost in this organization. |
| Kafka as the store | Rejected. Retention is not the store. Random access by conversation and seq is needed. |

## Consequences

Positive:

- Partitions are about 1 MB regardless of conversation activity.
- Latest-page and backwards-page reads are single-partition range scans.
- Linear horizontal scale by adding nodes.
- Clustering order gives keyset pagination without extra indexes.

Negative and accepted:

- Gap-fill reads that cross bucket boundaries issue one query per bucket. The fill size is bounded, so this is acceptable.
- Lightweight transactions for dedupe are expensive (about four round trips). They run once per send, and the partition key spreads contention by sender. The fallback is a Redis `SET NX` gate with the Cassandra write as the record of truth. This trade-off is accepted only after load testing.
- Operating ScyllaDB or Cassandra requires expertise: repair schedules, compaction tuning, tombstone monitoring.
- No ad hoc queries. Analytics reads from Kafka or a warehouse export.

## Invariants

- The primary key `(conversation_id, bucket, seq)` is unique. A re-insert of the same message is an idempotent overwrite, because the content is fixed by the dedupe record.
- Bucket is always `floor(seq / 5000)`, computed in one function used by all writers and readers.

## Revisit when

- Message volume per partition exceeds the assumed 1 MB by more than 10x in practice (bucket size is then reduced).
- LWT latency for dedupe exceeds the send budget at p99 under load.
- Storage cost requires tiering earlier than planned (E21).
