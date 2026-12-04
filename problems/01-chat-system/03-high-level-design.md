# 03 — High-Level Design

## 1. Architecture overview

```mermaid
flowchart LR
  subgraph Clients
    WEB["Web client (React, IndexedDB)"]
    MOB["Mobile clients"]
  end

  subgraph Edge
    LB["L4/L7 load balancer"]
    API["API gateway (auth, rate limits, routing)"]
  end

  subgraph Realtime
    GW["WebSocket gateway fleet"]
    REG[("Session registry (Redis)")]
  end

  subgraph Core
    CONV["Conversation service"]
    MSG["Message service (sequencer + write path)"]
    SYNC["Sync service"]
    FAN["Fan-out service"]
    PRES["Presence service"]
    PUSH["Push service"]
  end

  subgraph Data
    PG[("PostgreSQL: users, conversations, membership, leases")]
    SC[("ScyllaDB/Cassandra: messages, inbox, user events")]
    RC[("Redis: caches, dedupe, counters")]
    KF[["Kafka"]]
  end

  EXT["APNs / FCM"]

  WEB -- "wss" --> LB
  MOB -- "wss" --> LB
  WEB -- "https" --> LB
  MOB -- "https" --> LB
  LB --> GW
  LB --> API

  API --> CONV
  API --> MSG
  API --> SYNC
  GW -- "gRPC send" --> MSG
  GW -- "gRPC heartbeat" --> PRES
  GW --> REG

  MSG --> SC
  MSG --> PG
  MSG --> RC
  MSG -- "chat.messages.v1" --> KF
  CONV --> PG
  CONV -- "chat.membership.v1" --> KF
  SYNC --> SC
  SYNC --> RC

  KF --> FAN
  FAN --> SC
  FAN --> RC
  FAN -- "gRPC push" --> GW
  FAN -- "chat.push.v1" --> KF
  KF --> PUSH
  PUSH --> EXT
  PRES --> RC
```

## 2. Components and responsibilities

| Component | Responsibility | Scales by | State owned |
|-----------|----------------|-----------|-------------|
| **Load balancer** | TLS termination, routing of WebSocket and HTTP traffic, health checks | Instances | None |
| **API gateway** | Authentication of HTTP requests, rate limiting, request routing to services | Instances | None |
| **Gateway (WebSocket)** | Holds client sockets, authenticates the socket, forwards send frames to the Message service, pushes frames to sockets, enforces per-socket backpressure | Connections per node (about 100k) | Open sockets (in memory) |
| **Session registry** | Maps `user_id → device_id → gateway_id` with TTL | Redis cluster | Ephemeral session map |
| **Conversation service** | Create direct and group conversations, membership changes, metadata updates, role changes. Publishes membership events. | Stateless, scales with requests | None (Postgres) |
| **Message service** | Validates and authorizes sends, allocates sequence numbers via sequencer shards, dedupes, persists messages, publishes committed messages. Serves history reads. | Shards of conversations (consistent hashing) | In-memory sequence counters (with leases in Postgres) |
| **Sync service** | Serves the per-user event log from a cursor. Serves the inbox page. | Stateless | None |
| **Fan-out service** | Consumes committed messages. Writes per-user events and inbox rows for small conversations. Pushes live frames to gateways. Emits push jobs for offline members. | Kafka partitions | None (consumer offsets) |
| **Presence service** | Tracks device heartbeats and last-seen times. | Redis-backed | Ephemeral |
| **Push service** | Sends APNs and FCM notifications, applies mute and quiet-hour rules. | Queue consumers | Delivery attempts |

## 3. Data stores and why

| Store | Holds | Why this store | Why not the others |
|-------|-------|----------------|--------------------|
| **PostgreSQL** (sharded by `conversation_id` or `user_id`) | Users, devices, conversations, membership with versions, membership events, sequence leases, idempotent create requests | Transactions for membership changes and lease fencing. Strong constraints (unique direct key, role checks). Low write rate relative to messages. | Not used for messages or inbox, which are too write-heavy and too large for transactional concerns |
| **ScyllaDB or Cassandra** | Messages (partitioned by conversation and bucket), message lookup by ID, dedupe records, user event log, inbox, per-user conversation state | Write-optimized, linear horizontal scaling, time-series-friendly, wide partitions with clustering keys match access patterns exactly | Postgres would need heavy partitioning for 70k writes/s and 440 TB/year. Document stores lack the clustering order that makes keyset pagination cheap. |
| **Redis** | Session registry, caches (conversation metadata, membership lists), rate-limit counters, `user_seq` counters, WebSocket tickets | Sub-millisecond reads. Atomic counters. TTLs. | Not used as a source of truth for messages or membership |
| **Kafka** | Committed messages, membership changes, receipts, push jobs | Ordered per partition, replayable, decouples write path from fan-out. Partitioned by conversation for per-conversation ordering. | Not used as a database. Retention is short (3 days). |

## 4. Communication patterns

| Path | Pattern | Why |
|------|---------|-----|
| Client to gateway | WebSocket (JSON frames in v1, Protobuf later) | Bidirectional, low overhead, server push |
| Client to services (inbox, history, membership) | HTTPS REST | Cacheable, simple retries, standard tooling |
| Gateway to Message service | gRPC, routed by `conversation_id` | Typed, deadline-aware, streaming not required |
| Message service to Fan-out | Kafka (`chat.messages.v1`, key = `conversation_id`) | Decoupling, replay, per-conversation ordering |
| Fan-out to gateways | gRPC push, batched by gateway node | Batching amortizes per-message overhead for large groups |
| Services to caches | Redis commands | Latency |

## 5. Routing and sharding

### 5.1 Conversation ownership

Each conversation maps to one **sequencer shard** through `shard = hash(conversation_id) mod 1024`. Shards are assigned to Message service instances through a consistent hashing ring. An instance owns a set of shards, holds a lease on each shard in Postgres, and only allocates sequence numbers for conversations in shards it owns ([06](06-ordering-and-consistency.md)).

Gateways route send frames by the same function, so most sends reach the owner in one hop. A misrouted send is forwarded once. The owner is authoritative whatever the routing says, because the block allocation is fenced (see [06](06-ordering-and-consistency.md)).

### 5.2 User ownership

Users have no single owner. Their inbox and event log are partitioned in ScyllaDB by `user_id`. Their session registry entries are keyed by `user_id` in Redis.

### 5.3 Regions

Each conversation has a home region. Its sequencer, its messages, and its membership writes live there. Clients in other regions reach the home region for writes and may read from a local replica. Multi-region is covered in [15](15-extensions-and-roadmap.md).

## 6. Key flows (summary)

| Flow | Summary | Detail |
|------|---------|--------|
| Cold start | Authenticate, fetch first inbox page, open the socket with cursor, sync | [13 WF-1](13-workflows.md) |
| Open conversation | Load recent messages from local cache, then fetch latest from the server, then page older on scroll | [04](04-conversation-listing.md), [13 WF-2](13-workflows.md) |
| Send | Optimistic local insert, socket send, sequencer assigns `seq`, commit, ack, fan-out | [05](05-messaging-send-receive.md), [13 WF-3](13-workflows.md) |
| Receive online | Fan-out pushes frame to gateway, client inserts by `seq` | [05](05-messaging-send-receive.md), [13 WF-4](13-workflows.md) |
| Send offline and flush | Outbox persists sends, flushes in order on reconnect | [07](07-offline-and-sync.md), [13 WF-5](13-workflows.md) |
| Reconnect and catch-up | Socket hello with cursor, sync from user event log, gap fill per conversation | [07](07-offline-and-sync.md), [13 WF-6](13-workflows.md) |
| Group membership change | Conversation service commits membership, relays a system message through the sequencer | [08](08-group-chat.md), [13 WF-8](13-workflows.md) |

## 7. Why this shape

- **Separate write path from fan-out.** A slow recipient or a large group cannot slow the sender's ack. The sender's ack depends only on the commit.
- **Durable path separate from live path.** Live frames are best-effort. The user event log and the conversation history make the durable path. This is what makes offline catch-up correct without requiring every gateway to be perfect.
- **Narrow ordering domain.** Ordering is needed only within a conversation. Everything else (inbox order, fan-out parallelism, cross-conversation delivery) can be concurrent. This keeps sequencing cheap.
- **Stateless services except the sequencer and the gateways.** Scaling and deployment stay simple. The two stateful roles have explicit leases and drain procedures ([14](14-reliability-security-observability.md)).
