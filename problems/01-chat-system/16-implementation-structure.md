# 16 — Implementation Structure

This document describes how the design would be laid out as code, if it were built. It is a proposal. The case study itself lives in the repository you are reading, and the implementation would be a separate repository (or a monorepo) with the structure below.

## 1. Language and framework choices

| Area | Choice | Reason |
|------|--------|--------|
| Web client | TypeScript, React 18+, Vite, Zustand, Dexie, TanStack Virtual, Vitest, Playwright | Matches the rendering and offline needs in [12](12-frontend-design.md). |
| Backend services | TypeScript on Node.js 22 (Fastify for HTTP, `@grpc/grpc-js` for internal RPC) | One language across client and server for shared protocol types. |
| Gateway | Option A: Node.js with `ws`. Option B: Go, if connection density demands it. | Gateway memory per connection drives this. Node is enough for about 50k connections per process with tuning. Go is recommended at scale. |
| Sequencer | Same as Message service. Kept in its own process so it can be scaled and deployed separately. | Lease logic benefits from isolation. |
| Protocol | Protocol Buffers for internal gRPC and Kafka payloads. JSON for public REST and WebSocket in v1. | Typed internal contracts. Public JSON is easier to debug. |
| Data access | Postgres: Kysely (typed SQL). Scylla: `cassandra-driver` with prepared statements. Redis: `ioredis`. | Explicit queries match the access-pattern-first design. |
| Messaging | Kafka with KafkaJS or `node-rdkafka` | Standard. |
| Testing | Vitest (unit), Testcontainers (integration with Postgres, Scylla, Redis, Kafka), k6 (load), TLA+ (sequencer model) | Realistic dependencies in CI. |
| Observability | OpenTelemetry SDK, Prometheus, Grafana, structured logs to a log store | Vendor-neutral. |
| Infrastructure | Kubernetes, Helm, Terraform, GitOps | Standard operational model. |

## 2. Repository layout (monorepo)

```text
chat-system/
├── README.md
├── package.json                    # workspaces
├── pnpm-workspace.yaml
├── tsconfig.base.json
├── .github/
│   └── workflows/                  # CI: lint, unit, integration, e2e, build, deploy
├── proto/                          # protobuf contracts (internal)
│   ├── chat/v1/messages.proto
│   ├── chat/v1/sequencer.proto
│   ├── chat/v1/gateway.proto
│   ├── chat/v1/fanout.proto
│   └── chat/v1/common.proto
├── contracts/
│   ├── openapi/chat.v1.yaml        # public REST contract
│   ├── ws/frames.v1.md             # WebSocket frame contract (also typed in packages/protocol)
│   └── events/                     # Kafka event schemas (JSON schema or proto)
├── packages/
│   ├── protocol/                   # shared TypeScript types, validators, frame codecs
│   ├── domain/                     # pure domain logic: ids, ordering, cursors, limits (no I/O)
│   ├── sync-core/                  # client sync engine: no React, no DOM (used by web and tests)
│   ├── ui/                         # design system primitives
│   ├── observability/              # tracing, metrics, logger wrappers
│   ├── testing/                    # fakes, fixtures, builders, deterministic clock
│   └── config/                     # shared eslint, tsconfig, vitest config
├── services/
│   ├── gateway/
│   ├── message-service/
│   ├── conversation-service/
│   ├── sync-service/
│   ├── fanout-service/
│   ├── presence-service/
│   ├── push-service/
│   └── reconciler/                 # outbox and consistency jobs
├── apps/
│   └── web/                        # React client (see 12 for structure)
├── schema/
│   ├── postgres/
│   │   ├── migrations/             # forward-only SQL migrations
│   │   └── schema.sql              # reference copy of current schema
│   └── scylla/
│       ├── migrations/             # CQL migrations
│       └── schema.cql
├── infra/
│   ├── helm/                       # charts per service
│   ├── terraform/                  # clusters, databases, Kafka, Redis, networking
│   ├── kafka/topics.yaml           # topic definitions (names, partitions, retention)
│   └── dashboards/                 # Grafana JSON, alert rules
├── tests/
│   ├── integration/                # service integration with Testcontainers
│   ├── e2e/                        # cross-service and client scenarios
│   ├── load/                       # k6 scripts and scenarios
│   ├── chaos/                      # fault injection scenarios
│   └── models/                     # TLA+ specs and model configs
└── docs/
    ├── adr/                        # copy or link to case-study ADRs, plus implementation ADRs
    └── runbooks/                   # one file per alert
```

## 3. Service internal layout

Every service follows the same hexagonal layout, so engineers can move between services without relearning structure.

```text
services/message-service/
├── src/
│   ├── main.ts                     # composition root: wires adapters into use cases
│   ├── config/
│   │   └── config.ts               # typed env config, validated at boot
│   ├── transport/
│   │   ├── grpc/
│   │   │   ├── messageServer.ts    # gRPC handlers, deadline and metadata handling
│   │   │   └── errors.ts           # domain error to gRPC status mapping
│   │   └── health.ts               # liveness and readiness (lease status aware)
│   ├── application/
│   │   ├── sendMessage.ts          # use case (see 09 section 1.3)
│   │   ├── getHistory.ts
│   │   ├── recordCursor.ts
│   │   └── relaySystemMessage.ts
│   ├── domain/
│   │   ├── message.ts              # types, builders, validation
│   │   ├── errors.ts               # SendErrorCode and friends
│   │   └── limits.ts
│   ├── sequencing/
│   │   ├── blockAllocator.ts       # see 09 section 1.4
│   │   ├── leaseManager.ts         # see 09 section 1.5
│   │   └── shardRouter.ts          # hash to shard, ownership lookup
│   ├── ports/                      # interfaces the application depends on
│   │   ├── messageStore.ts
│   │   ├── dedupeStore.ts
│   │   ├── leaseStore.ts
│   │   ├── membershipReader.ts
│   │   ├── eventPublisher.ts
│   │   ├── rateLimiter.ts
│   │   └── clock.ts
│   ├── adapters/
│   │   ├── scylla/
│   │   │   ├── messageStore.ts
│   │   │   └── dedupeStore.ts
│   │   ├── postgres/
│   │   │   └── leaseStore.ts
│   │   ├── redis/
│   │   │   ├── membershipCache.ts
│   │   │   └── rateLimiter.ts
│   │   └── kafka/
│   │       └── eventPublisher.ts
│   └── observability/
│       ├── metrics.ts
│       └── tracing.ts
├── test/
│   ├── unit/                       # use cases with in-memory ports
│   ├── integration/                # adapters with Testcontainers
│   └── contract/                   # gRPC and event contracts
├── Dockerfile
├── package.json
└── README.md
```

The `application/` layer depends only on `ports/`. Adapters implement the ports. This makes the send use case testable with in-memory fakes, and the same tests cover every failure branch in [05](05-messaging-send-receive.md) §3.2.

## 4. Client (web) structure

The client structure is in [12](12-frontend-design.md) §10. The key rule is that `packages/sync-core` contains the engine. The web app imports the engine and wires it to Dexie, the WebSocket, and the store. This makes the engine usable from tests, from a future desktop shell, and from a React Native client.

```text
apps/web/src/sync/  →  thin adapters only:
  socketAdapter.ts      implements packages/sync-core transport interface on WebSocket
  dbAdapter.ts          implements packages/sync-core storage interface on Dexie
  restAdapter.ts        implements packages/sync-core REST interface on fetch
```

## 5. Configuration

Configuration is typed, validated at boot, and read from environment variables with defaults documented in one place.

| Setting | Default | Notes |
|---------|---------|-------|
| `SEQ_BLOCK_SIZE` | 100 | See [06](06-ordering-and-consistency.md) §3.2 |
| `SEQ_LEASE_MS` | 10000 | |
| `SEQ_FAILOVER_WAIT_MS` | 12000 | Lease plus max write timeout |
| `SMALL_GROUP_MAX` | 256 | Fan-out threshold |
| `MEMBERSHIP_CACHE_TTL_MS` | 5000 | Staleness bound |
| `USER_EVENTS_TTL_S` | 604800 | 7 days |
| `DEDUPE_TTL_S` | 604800 | 7 days |
| `OUTBOX_MAX_AGE_H` | 72 | Client setting, shipped in bootstrap config |
| `WS_OUTBOUND_QUEUE_MAX` | 1000 | Frames |
| `WS_PING_INTERVAL_MS` | 25000 | |
| `SEND_RATE_BURST` | 20 | Per 10 seconds |
| `SEND_RATE_SUSTAINED_PER_MIN` | 300 | |

## 6. Testing layout and strategy

| Level | Location | What it proves | Runs |
|-------|----------|----------------|------|
| Unit | `packages/domain`, `packages/sync-core`, `services/*/test/unit` | Pure logic: sorting, cursors, block allocation, dedupe decisions | Every commit |
| Property | `packages/sync-core/test/property` | Any delivery order yields the same final timeline | Every commit |
| Contract | `contracts/`, `services/*/test/contract` | Public and internal schemas stay compatible | Every commit |
| Integration | `tests/integration` | Adapters against real Scylla, Postgres, Redis, Kafka | Every merge |
| End to end | `tests/e2e` | Two clients, real backend in an ephemeral environment | Nightly and pre-release |
| Load | `tests/load` | 1x and 3x peak profiles, latency budgets | Pre-release |
| Chaos | `tests/chaos` | Owner kill, partition, gateway kill, Kafka loss | Daily in staging |
| Model | `tests/models` | Sequencer and fencing invariants | On change to sequencing |

### 6.1 Deterministic time

All time-dependent code takes a `Clock` port. Tests use a manual clock, so lease expiry, debounce windows, and backoff are tested without sleeping.

### 6.2 Fault injection

The `testing` package provides fault-injecting adapters: a store that fails the Nth write, a publisher that delays acks, a socket that delivers frames in a chosen order. These are used in integration tests to force each row of the failure tables in [05](05-messaging-send-receive.md) §8 and [14](14-reliability-security-observability.md) §1.

## 7. Delivery pipeline

```mermaid
flowchart LR
  PR["Pull request"] --> LINT["Lint and types"]
  LINT --> UNIT["Unit and property tests"]
  UNIT --> CONTRACT["Contract checks"]
  CONTRACT --> BUILD["Build images"]
  BUILD --> INT["Integration (Testcontainers)"]
  INT --> STAGE["Deploy to staging"]
  STAGE --> E2E["E2E and smoke"]
  E2E --> LOAD["Load test (nightly, pre-release)"]
  LOAD --> CANARY["Canary in production (1 shard group, 1 gateway pool)"]
  CANARY --> ROLL["Progressive rollout"]
```

Canary deployments use SLO guards: if the send error budget burns faster than the threshold during the canary window, the rollout halts and rolls back automatically.

## 8. Conventions

- **Commits** follow Conventional Commits. Each service has its own changelog.
- **ADRs** are numbered per repository. The case-study ADRs in this repository are the design decisions. Implementation decisions get their own ADRs in `docs/adr/`.
- **Feature flags** gate new message types, the large-group path, and E2EE experiments. Flags are typed and removed after rollout.
- **Dependencies** are pinned. Protocol and schema changes require reviewers from the client and server teams.
- **Ownership** is recorded in `CODEOWNERS`. The sequencer, the gateway, and the client sync engine each have named owners who review changes.
- **Documentation** lives beside the code it describes. Runbooks are linked from alerts. Design docs in this repository are updated when a decision changes, with a new ADR superseding the old one rather than an edit.

## 9. Local development

```bash
pnpm install
docker compose -f infra/local/compose.yaml up -d   # Postgres, Scylla (single node), Redis, Kafka (KRaft)
pnpm db:migrate                                    # Postgres and Scylla migrations
pnpm dev:services                                  # starts gateway, message, conversation, sync, fanout
pnpm dev:web                                       # Vite dev server
pnpm test                                          # unit and property tests
pnpm test:integration                              # Testcontainers
```

A local single-node Scylla is sufficient for functional work. Load and chaos tests run only in staging.
