# 14 — Reliability, Security, and Observability

## 1. Failure modes and mitigations

| # | Component | Failure | Detection | Impact | Mitigation | Recovery |
|---|-----------|---------|-----------|--------|------------|----------|
| F1 | Gateway node | Crash or OOM | Health check, socket close rate | Sockets on that node drop | Clients reconnect with jitter to another node. Sync covers missed frames. | Node restarts. Sessions re-register. |
| F2 | Gateway node | Slow consumer or stuck sockets | Outbound queue depth, overflow count | Single client affected | Bounded queue. Overflow closes socket with `4008`. | Client reconnects and syncs. |
| F3 | Gateway fleet | Mass reconnect after deploy or network blip | Connection rate | Load spike on gateways, sync API | Jittered reconnect, per-user backoff, admission control at the load balancer | Gradual recovery. Sync endpoint is rate-limited per device. |
| F4 | Message service instance | Crash | Lease expiry, error rate | Shards it owned are unavailable for about 12 s | Lease-based ownership, failover wait, client retries with `client_msg_id` | New owner takes shards. Sends resume. |
| F5 | Message service | GC pause or partition (zombie owner) | Lease renewal failure | Stale owner may still accept sends for a few seconds | Epoch fencing on block allocation. Failover wait covers in-flight writes. | Zombie fails allocation and stops. |
| F6 | ScyllaDB node | Failure | Driver and node metrics | None with RF = 3 and LOCAL_QUORUM | Quorum reads and writes, hinted handoff, read repair | Node replaced. Repair runs. |
| F7 | ScyllaDB datacenter | Outage | Cross-DC health | Home-region conversations unavailable for writes | v1: region failover is manual (see §3). Extension: active-active. | Restore or fail over. |
| F8 | Postgres primary | Failure | Replication lag, health | Membership writes and lease renewal fail | Synchronous standby, automatic failover (Patroni). Message sends continue on cached leases for up to 10 s. | Promote standby. |
| F9 | Redis node | Failure | Cluster health | Cache misses, presence lookups degrade, rate limiter weakens | Redis Cluster with replicas. Caches rebuild from source. Presence falls back to durable path. | Replica promotion. |
| F10 | Redis session registry | Stale entries | Push failures, registry age | Live frames dropped to a device | TTL 60 s. Durable path covers it. | Entries expire. |
| F11 | Kafka partition | Leader loss | Producer errors | Commit ack unaffected if the producer retries. Fan-out delayed. | Replication factor 3, `acks=all`, idempotent producer | Leader election |
| F12 | Fan-out consumer | Crash mid-batch | Consumer lag | Partial fan-out, delayed live frames | At-least-once. Clients dedupe by `message_id`. Reconciler. | Consumer restart from committed offset |
| F13 | Fan-out consumer | Lag growth | Consumer lag SLO | Delivery latency rises | Autoscale consumers by partition count. Shed large-group inbox refresh first. | Lag drains |
| F14 | Push provider (APNs, FCM) | Outage or throttling | Error rate | Notifications delayed | Retry with backoff. Notifications are hints, not data. | Provider recovers |
| F15 | Client | Crash mid-send | Outbox on reload | Pending message retried | Outbox persisted before send. Same `client_msg_id`. | Automatic on next launch |
| F16 | Client | Local store corrupt or evicted | Open error | Local cache lost | Cold start path. Outbox warning if pending. | Full resync |
| F17 | Network | Half-open socket | Missed pong (35 s) | Live frames silently stop | Ping and pong. Client detects and reconnects. | Reconnect and sync |
| F18 | Clock skew on servers | Drift > 1 s | Time sync metrics | Display timestamps off, lease timing risk | NTP or chrony. Leases use the database clock (`now()` in Postgres) for expiry comparisons. | Fix host time |
| F19 | Region outage | Full region down | Global health | Conversations homed there unavailable | Region failover runbook (manual v1). | Restore |

### 1.1 Blast radius

- No single component failure makes the whole product unavailable. The most severe single failure is a Postgres primary without a standby, which stops membership changes and lease renewal. Sends continue for up to the lease length on cached ownership, then stop for the affected shards.
- A conversation's availability depends on its shard owner and its home region. Other conversations are unaffected by a shard failure.

### 1.2 Timeouts and retries

| Call | Timeout | Retries | Backoff |
|------|---------|---------|---------|
| Client to gateway send | 10 s (ack) | Until outbox expiry | Exponential with jitter, 1 s to 60 s |
| Gateway to Message service | 2 s | 1 (only if idempotent by `client_msg_id`, which it is) | 50 ms |
| Message service to ScyllaDB | 1 s | 3 | Exponential, 20 ms base |
| Message service to Postgres (lease) | 500 ms | 3 | Exponential, 50 ms base |
| Fan-out to gateway | 300 ms | 0 (durable path covers it) | None |
| Fan-out to ScyllaDB | 2 s | Unlimited, with dead-letter after 10 minutes | Exponential, capped at 5 s |
| Client REST | 10 s | 3 for GET, 3 for POST with `Idempotency-Key` | Exponential with jitter |

Retries never happen on non-idempotent operations without a key. Every write path has an idempotency key or a natural key.

### 1.3 Circuit breakers

- Gateway to Message service: opens after 50% errors over 10 seconds. While open, the gateway returns `UNAVAILABLE` quickly, and the client backs off. This prevents a retry storm against a failing shard.
- Fan-out to gateway: a gateway that fails 5 consecutive pushes is skipped for 30 seconds. Its devices fall back to the durable path.
- Push service to provider: open on sustained errors, with a queue that holds notifications up to 1 hour.

### 1.4 Load shedding order

When the system is overloaded, shed in this order:

1. Typing indicators (drop first)
2. Large-group inbox refresh (delay)
3. Receipt propagation (batch wider)
4. Push notifications (queue)
5. Presence updates (coarsen)
6. Sync reads (rate limit per device)
7. Sends (last; they are rate limited per user and per conversation, and return `429` or `503` with `Retry-After`)

Sends are shed last because they are the user's own action and the only operation whose failure is visible as data loss to the sender if mishandled.

## 2. Durability and backups

| Data | Durability mechanism | Backup |
|------|----------------------|--------|
| Messages | RF = 3 across racks in the home region, LOCAL_QUORUM writes | Daily snapshots, incremental backups, retained 35 days. Cross-region copy (async) for disaster recovery. |
| Membership and metadata | Postgres synchronous standby, WAL archiving | Point-in-time recovery, 35 days |
| Dedupe records | Same as messages | Included in snapshots (TTL 7 days, so short) |
| User events and inbox | RF = 3, LOCAL_QUORUM | Not backed up separately. Rebuilt from messages and membership if lost, with an offline job. |
| Redis | Caches are rebuildable. Counters reseeded. | Not backed up |
| Kafka | RF = 3, `acks=all` | Retained 1–7 days. Not a backup. |

### 2.1 Acknowledged message guarantee

A message is acknowledged to the sender only after LOCAL_QUORUM commit in the home region. Losing a message therefore requires losing two of three replicas before repair. Repair runs continuously. Anti-entropy repair is scheduled per table, and a full repair cycle completes within 10 days.

### 2.2 Recovery objectives

| Scenario | RPO | RTO |
|----------|-----|-----|
| Node or rack loss | 0 | Minutes (automatic) |
| Postgres primary loss | 0 for committed metadata (synchronous standby) | Under 1 minute (automatic failover) |
| Shard owner loss | 0 for acknowledged messages | About 12 s (lease and failover wait) |
| Full home-region loss | Up to 5 minutes (async cross-region copy) | 1 hour (manual failover runbook, v1) |
| Accidental data deletion (operator error) | Up to 24 hours (snapshot) | Hours, with restore-to-side-cluster |

## 3. Region failover (v1 runbook summary)

1. Declare the region unavailable after health checks fail for 10 minutes and the on-call lead confirms.
2. Promote the cross-region copy of Postgres and Scylla for affected keyspaces.
3. Update the conversation directory so that conversations homed in the failed region point to the standby region. Shards are reassigned.
4. Accept that messages committed in the last few minutes before the failure may be missing from the standby (RPO). Clients resend pending outbox entries; committed-but-lost messages are the exception and are listed for manual reconciliation from the outbox of senders when they reconnect (the server reports the missing `client_msg_id` values on sync). This is a documented limitation in v1.
5. Fail back after the primary is healthy, through a planned migration.

## 4. Consistency verification

Continuous checks run in production on a sample of conversations:

| Check | Method | Alert |
|-------|--------|-------|
| Seq uniqueness | Count of `(conversation_id, seq)` duplicates in sampled buckets | Any duplicate |
| Seq ordering | `message_id` ULID order matches `seq` order within a conversation, allowing for ULIDs generated within the same millisecond | Violation rate above 0.001% |
| Dedupe consistency | Committed dedupe records have a matching message | Any mismatch |
| Fan-out completeness | For sampled messages, every small-group member has a user event | Missing events above 0.01% |
| Membership and system message | Every `membership_events` row with `relayed_seq` has a system message at that seq | Any mismatch |
| Inbox vs state | Inbox row sort key matches state `sort_ts` | Any mismatch |

## 5. Security

### 5.1 Authentication

- Access tokens are JWTs with a 15-minute lifetime, signed by the identity service (RS256 or EdDSA). Services verify signatures and expiry locally using cached public keys.
- Refresh tokens are opaque, rotated on each use, stored in an HttpOnly, SameSite=Strict cookie for the web client, and bound to the device.
- The WebSocket authenticates with a single-use ticket (60 seconds). The ticket is never in the URL. The socket is re-authenticated before the access token expires.
- Device registration binds `device_id` to the user. A device ID presented by another user is rejected.

### 5.2 Authorization

- Every operation checks membership and role. Checks happen in the service that owns the data, not only at the gateway.
- Membership checks use the membership cache with the staleness bound documented in [06](06-ordering-and-consistency.md) §7.1.
- Conversation IDs are UUIDs (not guessable). Unknown or unauthorized IDs return `404`, not `403`, so membership cannot be probed.
- Tenant boundaries are not part of v1. If added, every table key includes a tenant prefix, and checks include the tenant.

### 5.3 Input validation

| Input | Rule |
|-------|------|
| Message body | UTF-8, NFC normalized, 1 to 4,000 characters (grapheme-aware count), no control characters except newline and tab, rejected above limit |
| IDs | Strict UUID or ULID format |
| Cursor | Opaque, base64url, decoded and validated. Invalid cursors return `400`. |
| Frames | JSON schema validated per frame type. Unknown frame types return `error`. Frame size limit 16 KB. |
| Headers | `Idempotency-Key` ≤ 128 characters, printable ASCII |

### 5.4 Output encoding

- The client renders message bodies as text. No HTML is interpreted. React escapes by default, and the code never uses `dangerouslySetInnerHTML` for message content.
- Links in messages are detected by a parser that allows `http` and `https` schemes only. Links open with `rel="noopener noreferrer"`.
- Server-side, bodies are stored as provided after normalization. Sanitization happens at render, so a future client can choose its own policy.

### 5.5 Rate limiting and abuse

| Control | Mechanism |
|---------|-----------|
| Send rate | Token bucket per user, 20 per 10 s burst, 300 per minute |
| Membership churn | 600 changes per minute per group, and invite link joins at 300 per minute |
| New account throttle | Lower limits for accounts under 24 hours old (extension) |
| Spam detection | Hooks at the send path, with a synchronous fast path (keyword and pattern) and an asynchronous classifier. Messages are never blocked silently by the async classifier. |
| Reporting | Report action creates an abuse case with the last N messages (copied, not linked to the live data) |
| Blocking | A block record prevents direct conversation creation and sends from the blocked user to the blocker's direct conversations |

### 5.6 Data protection

- TLS 1.3 for all client traffic. mTLS between internal services.
- Encryption at rest for all stores (volume encryption, plus per-table encryption where supported).
- Push tokens and any personal data in logs are masked. Logs never contain message bodies. Traces contain IDs only.
- Message bodies are not written to metrics or error reporting. Error reports include `message_id` and `conversation_id`, not text.
- Data subject requests: export and deletion are asynchronous jobs that operate on the tables listed in [11](11-database-design.md) §6.

### 5.7 End-to-end encryption

Not in v1 (A8). The design leaves the path open:

- The message body is opaque to the sequencer and fan-out, so it can be replaced by ciphertext without changing ordering.
- Previews, search indexing, and abuse classifiers would need client-side or metadata-only designs.
- Group key management hooks into the membership transaction ([08](08-group-chat.md) §8).

### 5.8 Threat notes

| Threat | Mitigation |
|--------|------------|
| Token theft | Short access tokens. Refresh rotation with reuse detection (revoke the chain on reuse). Device binding. |
| Replay of a send | `client_msg_id` dedupe. Ticket single use. |
| Forged `user_id` in frames | Identity comes from the authenticated session, never from the frame. |
| Enumerating conversations | UUIDs and `404` responses |
| Malicious large payloads | Frame and body limits. Gateway enforces before forwarding. |
| Denial of service through sync | Per-device sync rate limit and lookback cap of 50 events |
| Insider access to messages | Access logging on message reads for support tooling, with just-in-time access |

## 6. Observability

### 6.1 Metrics (RED and USE)

| Area | Metric | Type | Labels (low cardinality) |
|------|--------|------|--------------------------|
| Send | `chat_send_total` | Counter | `result`, `error_code` |
| Send | `chat_send_latency_seconds` | Histogram | `stage` (validate, membership, dedupe, seq, insert, publish) |
| Sequencer | `chat_seq_blocks_reserved_total` | Counter | `shard_group` |
| Sequencer | `chat_seq_failover_wait_seconds` | Histogram | |
| Sequencer | `chat_seq_lease_lost_total` | Counter | |
| Fan-out | `chat_fanout_lag_seconds` | Gauge | `partition` |
| Fan-out | `chat_fanout_targets` | Histogram | `path` (small, large) |
| Delivery | `chat_live_push_total` | Counter | `result` (delivered, not_found, timeout) |
| Gateway | `chat_ws_connections` | Gauge | `gateway` |
| Gateway | `chat_ws_overflow_closes_total` | Counter | |
| Gateway | `chat_ws_frame_rtt_seconds` | Histogram | |
| Sync | `chat_sync_events_per_request` | Histogram | |
| Sync | `chat_resync_required_total` | Counter | |
| Client (RUM) | `client_send_to_ack_ms` | Histogram | `connection_state` |
| Client (RUM) | `client_delivery_latency_ms` | Histogram | |
| Client (RUM) | `client_list_scroll_fps` | Histogram | |
| Storage | `scylla_read_latency`, `scylla_write_latency`, `scylla_tombstone_scanned` | Histogram, Counter | `table` |
| Postgres | `pg_lock_wait_seconds`, `pg_replication_lag_seconds` | Histogram, Gauge | |
| Redis | `redis_memory_used`, `redis_evicted_keys` | Gauge, Counter | |

Client metrics are sampled and sent in batches. No user identifiers are attached.

### 6.2 SLO alerts

| Alert | Condition | Severity |
|-------|-----------|----------|
| Send availability burn | Error budget burn rate above 14x over 1 hour | Page |
| Send latency | p99 above 300 ms for 10 minutes | Page |
| Delivery latency | p99 above 1 s for 10 minutes | Page |
| Fan-out lag | Above 5 s for 5 minutes on any partition | Page |
| Sequencer failover wait | Above 15 s | Page |
| Consistency check failure | Any sequence duplicate or missing event | Page |
| Postgres replication lag | Above 5 s | Ticket, page if sustained |
| Tombstone ratio | Above threshold on `inbox_by_user` | Ticket |
| Gateway overflow closes | Above 1% of sockets per hour | Ticket |

### 6.3 Tracing

- Every request carries a `request_id`, propagated through gRPC metadata and Kafka headers.
- Traces span the send path end to end: gateway, Message service stages, commit, Kafka publish, fan-out, gateway push. The trace is continued in fan-out through the Kafka header.
- Sampling: 1% of sends head-sampled. All sends with errors or latency above 500 ms are tail-sampled.
- Trace attributes include IDs and stage timings, never message bodies.

### 6.4 Logs

- Structured JSON. Fields: `ts`, `level`, `service`, `request_id`, `user_id` (hashed in long-term storage), `conversation_id`, `message_id`, `event`, `code`.
- No message bodies, tokens, or push tokens.
- Retention: 14 days in hot storage, 90 days archived.

### 6.5 Dashboards

- **Send path.** Success rate, p50 and p99 per stage, error codes, rate limits.
- **Delivery.** Fan-out lag per partition, live push result breakdown, online device count.
- **Realtime.** Connections per gateway, reconnect rate, overflow closes, frame RTT.
- **Sequencer.** Blocks per second, lease churn, failover waits, per-shard load.
- **Storage.** Read and write latency per table, tombstones, compaction backlog, disk per node.
- **Client health.** Send-to-ack distribution, delivery latency, crash-free sessions, outbox age distribution.

### 6.6 Runbooks

Each alert links to a runbook. Minimum runbooks: sequencer failover, fan-out lag, Postgres failover, region failover, gateway mass reconnect, tombstone storm, outbox backlog spike.

## 7. Testing for reliability

| Test | Scope | Frequency |
|------|-------|-----------|
| Model checking of sequencer and fencing | Design | On change |
| Property tests for client timeline | Client | Every build |
| Integration tests: send, dedupe, retry | Message service with real Scylla and Postgres in containers | Every build |
| Chaos: kill owners during allocation | Staging | Daily |
| Chaos: partition owner from Postgres | Staging | Weekly |
| Chaos: kill gateways during load | Staging | Weekly |
| Chaos: Kafka broker loss | Staging | Weekly |
| Load test at 3x peak | Staging | Before each major release |
| Soak test (72 h at 1x) | Staging | Before each major release |
| Game day (region failover) | Staging and production runbook | Quarterly |
| Client offline soak | Device farm | Each release |

## 8. Operational procedures

- **Deploy.** Gateways drain (§4.4 in [09](09-low-level-design.md)). Message service deploys one shard group at a time, with lease handover. Fan-out consumers roll with consumer group rebalancing. Schema changes are expand-and-contract.
- **Capacity.** Reviewed monthly against the estimates in [02](02-requirements.md). Connection count and fan-out lag set the scale triggers.
- **On-call.** Primary on-call owns the SLO alerts. Secondary owns storage and Kafka.
- **Incident review.** Blameless. Each incident that breaches an SLO produces an ADR or a runbook change.
