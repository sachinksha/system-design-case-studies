# 10 — API Design

Two interfaces: a REST API for resources (inbox, metadata, membership, history, sync) and a WebSocket protocol for real-time traffic (send, live delivery, cursors). Both are versioned under `/v1`.

## 1. Conventions

| Topic | Convention |
|-------|------------|
| Base URL | `https://api.example.chat/v1` and `wss://realtime.example.chat/v1/ws` |
| Format | JSON, UTF-8. Field names in `snake_case` on the wire. |
| Identifiers | UUID strings for users, devices, conversations. ULID strings for message IDs and `client_msg_id`. |
| Time | ISO-8601 UTC strings with millisecond precision, for example `2026-12-04T05:19:00.123Z`. |
| Auth | `Authorization: Bearer <access_token>` (JWT, 15-minute lifetime). WebSocket uses a ticket (§4.1). |
| Pagination | Keyset cursors, opaque, base64url-encoded. `limit` default 30, max 100. Never offset. |
| Idempotency | `Idempotency-Key` header on non-idempotent creates. Stored for 24 hours. |
| Concurrency | `If-Match: <version>` on updates to versioned resources. `412` when stale. |
| Errors | RFC 9457 `application/problem+json`. Stable `code` field. |
| Rate limits | `RateLimit-Limit`, `RateLimit-Remaining`, `RateLimit-Reset` on responses. `429` plus `Retry-After`. |
| Versioning | Path version `/v1`. Additive changes only within a version. Removed fields and changed semantics require `/v2`. |
| Unknown fields | Clients ignore unknown fields. Servers reject unknown fields on write requests. |

## 2. REST endpoints

### 2.1 Summary

| Method | Path | Purpose | Idempotent |
|--------|------|---------|------------|
| GET | `/v1/conversations` | Inbox page | Yes |
| POST | `/v1/conversations` | Create direct or group conversation | With `Idempotency-Key` (groups), natural key (direct) |
| GET | `/v1/conversations/{id}` | Conversation metadata and caller's state | Yes |
| PATCH | `/v1/conversations/{id}` | Update title, avatar, settings (`If-Match`) | Yes with `If-Match` |
| GET | `/v1/conversations/{id}/members` | Member list (cursor paged) | Yes |
| POST | `/v1/conversations/{id}/members` | Add members | Yes (set semantics) |
| DELETE | `/v1/conversations/{id}/members/{userId}` | Remove member | Yes |
| PATCH | `/v1/conversations/{id}/members/{userId}` | Change role | Yes with `If-Match` |
| POST | `/v1/conversations/{id}/leave` | Leave group | Yes |
| GET | `/v1/conversations/{id}/messages` | History page by `seq` | Yes |
| POST | `/v1/conversations/{id}/messages` | Send (HTTP fallback for the socket) | Yes via `client_msg_id` |
| PUT | `/v1/conversations/{id}/read-cursor` | Advance read cursor (monotonic) | Yes |
| GET | `/v1/sync` | Events after a user cursor | Yes |
| POST | `/v1/ws/tickets` | Issue a short-lived WebSocket ticket | No |

### 2.2 Inbox

```http
GET /v1/conversations?limit=30&cursor=eyJzIjoiMjAyNi0xMi0wNFQwNTowMDowMC4wMDBaIiwiYyI6IjlmMmQifQ
Authorization: Bearer eyJhbGciOi...
```

```json
{
  "items": [
    {
      "conversation_id": "9f2d6c1e-5b7a-4a3e-9d1f-2a6c8e0b4f11",
      "type": "group",
      "title": "Weekend plans",
      "avatar_url": "https://cdn.example.chat/a/9f2d.jpg",
      "preview": {"sender_id": "b1c4...", "body": "Saturday 10am works", "server_ts": "2026-12-04T05:18:59.812Z"},
      "last_seq": 1204,
      "last_read_seq": 1199,
      "unread_count": 5,
      "muted": false,
      "pinned": false,
      "member_count": 8,
      "sort_ts": "2026-12-04T05:18:59.812Z",
      "state_version": 318
    }
  ],
  "next_cursor": "eyJzIjoiMjAyNi0xMi0wNFQwNDozMDowMC4wMDBaIiwiYyI6IjQ0YTEifQ",
  "server_user_seq": 88470
}
```

`server_user_seq` is returned so that a client that starts from a fresh inbox can set its sync cursor without a separate call ([07](07-offline-and-sync.md) §8).

### 2.3 Create conversation

Direct conversations are idempotent by their natural key (the sorted pair of user IDs). Groups require `Idempotency-Key`.

```http
POST /v1/conversations
Idempotency-Key: 3e7b1f0a-8c2d-4d9e-b5a1-7f0c2e9d6a48
Content-Type: application/json

{
  "type": "group",
  "title": "Weekend plans",
  "member_ids": ["b1c4...", "c7d2..."],
  "history_policy": "from_join"
}
```

Response `201 Created` with a `Location` header. A replay with the same key and body returns `200` with the same resource. A replay with the same key and a different body returns `422 IDEMPOTENCY_KEY_REUSED`.

```json
{
  "conversation_id": "9f2d6c1e-5b7a-4a3e-9d1f-2a6c8e0b4f11",
  "type": "group",
  "title": "Weekend plans",
  "member_count": 3,
  "members_version": 1,
  "history_policy": "from_join",
  "created_at": "2026-12-04T05:00:00.000Z"
}
```

For a direct conversation whose partner has blocked the caller, the response is `201` with the same conversation for both users, and sends are rejected with `403 BLOCKED`. The block is not disclosed in the create response.

### 2.4 Add members

```http
POST /v1/conversations/9f2d.../members
If-Match: 1
Idempotency-Key: 6a1e...
Content-Type: application/json

{"user_ids": ["d4e5...", "e8f9..."]}
```

Response `200` with the new `members_version`. If `If-Match` is stale, `412 PRECONDITION_FAILED` with the current version in the problem body. Adding a user already in the group is a no-op for that user.

### 2.5 History

```http
GET /v1/conversations/9f2d.../messages?before_seq=1204&limit=50
```

| Parameter | Meaning |
|-----------|---------|
| `before_seq` | Return messages with `seq < before_seq`, newest first. Used to page backwards. |
| `after_seq` | Return messages with `seq > after_seq`, oldest first. Used to fill gaps forward. |
| `around_seq` | Return a window around a seq (for jump-to-message, extension). |
| `limit` | Default 50, max 200. |

Exactly one of `before_seq`, `after_seq`, `around_seq`, or none (latest page). Mixing them returns `400`.

```json
{
  "messages": [
    {
      "message_id": "01JFA0X7ZK3V1W2X9Y8Z7Q6R5S",
      "conversation_id": "9f2d6c1e-5b7a-4a3e-9d1f-2a6c8e0b4f11",
      "seq": 1203,
      "sender_id": "b1c4...",
      "sender_device_id": "5f1c...",
      "client_msg_id": "01JFA0V9M2N3P4Q5R6S7T8U9VA",
      "type": "text",
      "body": "Saturday 10am works",
      "server_ts": "2026-12-04T05:18:59.812Z",
      "membership_version": 3
    }
  ],
  "has_more": true,
  "server_last_seq": 1204,
  "joined_at_seq": 1,
  "left_at_seq": null
}
```

`server_last_seq` is the highest committed seq at response time. The client uses it as the fill target ([06](06-ordering-and-consistency.md) §5.2). `joined_at_seq` and `left_at_seq` tell the client the visibility window for this member.

System messages carry `type: "system"` and a `body` with a machine-readable `system` object (for example `{"action": "added", "user_ids": [...]}`), so clients can render them in their locale.

### 2.6 Send over HTTP (fallback)

The primary send path is the WebSocket. HTTP is used when the socket is unavailable for a long time, and by server-side integrations.

```http
POST /v1/conversations/9f2d.../messages
Content-Type: application/json

{
  "client_msg_id": "01JFA0V9M2N3P4Q5R6S7T8U9VA",
  "type": "text",
  "body": "Saturday 10am works",
  "sender_device_id": "5f1c..."
}
```

Response `201` with the committed message, or `200` if it was a duplicate. The same validation, dedupe, and sequencing apply as on the socket.

### 2.7 Read cursor

```http
PUT /v1/conversations/9f2d.../read-cursor
Content-Type: application/json

{"seq": 1204}
```

Response `204`. The server applies `max(current, seq)`. A lower value is accepted and ignored, so retries and out-of-order requests are safe.

### 2.8 Sync

```http
GET /v1/sync?cursor=88362&limit=500
```

```json
{
  "events": [
    {"user_seq": 88363, "type": "message", "conversation_id": "9f2d...", "seq_hint": 1203},
    {"user_seq": 88364, "type": "membership", "conversation_id": "a3b4...", "version_hint": 7},
    {"user_seq": 88365, "type": "receipt", "conversation_id": "9f2d...", "last_read_seq": 1204}
  ],
  "next_cursor": 88365,
  "has_more": false
}
```

If the cursor is older than retention, the response is:

```http
HTTP/1.1 410 Gone
Content-Type: application/problem+json

{
  "type": "https://api.example.chat/problems/resync-required",
  "title": "Resync required",
  "status": 410,
  "code": "RESYNC_REQUIRED",
  "retention_days": 7
}
```

### 2.9 Errors

| HTTP | Code | Meaning | Retryable |
|------|------|---------|-----------|
| 400 | `INVALID_REQUEST` | Malformed body or parameters | No |
| 401 | `UNAUTHENTICATED` | Missing or expired token | After refresh |
| 403 | `NOT_A_MEMBER` | Caller is not a member | No |
| 403 | `POSTING_NOT_ALLOWED` | Announcement group, caller is not admin | No |
| 403 | `BLOCKED` | Direct conversation blocked | No |
| 404 | `NOT_FOUND` | Conversation does not exist or caller cannot see it | No |
| 409 | `IN_PROGRESS` | Duplicate send being completed | Yes, same key |
| 410 | `RESYNC_REQUIRED` | Sync cursor outside retention | Full resync |
| 412 | `PRECONDITION_FAILED` | `If-Match` version is stale | After refetch |
| 413 | `BODY_TOO_LARGE` | Message above 4,000 characters | No |
| 422 | `IDEMPOTENCY_KEY_REUSED` | Same key with different body | No |
| 429 | `RATE_LIMITED` | Too many requests | Yes, after `Retry-After` |
| 503 | `UNAVAILABLE` | Shard failover or dependency down | Yes, with backoff |

`404` is returned instead of `403` for conversations the caller has never been a member of, so that conversation IDs cannot be probed.

Example problem document:

```json
{
  "type": "https://api.example.chat/problems/not-a-member",
  "title": "You are not a member of this conversation",
  "status": 403,
  "code": "NOT_A_MEMBER",
  "instance": "/v1/conversations/9f2d.../messages",
  "request_id": "req_01JFA0ZB3C4D5E6F7G8H9J0K1L"
}
```

## 3. Versioning and evolution

- Additive changes (new optional fields, new endpoints, new frame types, new enum values clients must tolerate) are allowed in `v1`.
- Clients must ignore unknown frame types and fields. Unknown `type` values in events are logged and skipped.
- Breaking changes require `/v2` with a deprecation window of at least six months.
- The WebSocket protocol has a `protocol` field in `hello`. The server rejects versions below its minimum with close code `4426 UPGRADE_REQUIRED`.

## 4. WebSocket protocol

### 4.1 Connection

1. Client calls `POST /v1/ws/tickets` with its access token. The response is a ticket valid for 60 seconds, single use.
2. Client opens `wss://realtime.example.chat/v1/ws`.
3. Client sends `hello` with the ticket. The ticket is never placed in the URL, so it does not appear in access logs.
4. Server responds with `hello_ok` or closes with `4001 UNAUTHENTICATED`.

The access token is refreshed before expiry. The socket is re-authenticated by sending a `reauth` frame with a new ticket, without reconnecting.

### 4.2 Frame envelope

Every frame is a JSON object with a type field `t`. Client frames may include `req` (a request ID). The server echoes `req` in the direct response.

```json
{"t": "send", "req": "r-17", "conversation_id": "9f2d...", "client_msg_id": "01JFA0V9...", "body": "hi"}
```

### 4.3 Client to server frames

| Frame | Fields | Purpose |
|-------|--------|---------|
| `hello` | `protocol`, `ticket`, `device_id`, `user_seq`, `app_version` | Authenticate and start a session. `user_seq` is the sync cursor. |
| `send` | `req`, `conversation_id`, `client_msg_id`, `body` | Send a text message |
| `delivered` | `conversation_id`, `seq` | Cumulative delivery ack for this device (debounced) |
| `read` | `conversation_id`, `seq` | Advance read cursor (debounced) |
| `typing` | `conversation_id` | Ephemeral typing indicator. Not stored. |
| `ping` | none | Keepalive. Server replies `pong`. |
| `reauth` | `ticket` | Refresh authentication without reconnecting |

Example `hello`:

```json
{"t": "hello", "protocol": 1, "ticket": "tkt_9Qz...", "device_id": "5f1c...", "user_seq": 88412, "app_version": "1.14.2"}
```

### 4.4 Server to client frames

| Frame | Fields | Purpose |
|-------|--------|---------|
| `hello_ok` | `server_time`, `server_user_seq`, `resync`, `heartbeat_ms` | Session accepted. `resync = true` means run full resync. |
| `send_ack` | `req`, `client_msg_id`, `conversation_id`, `message_id`, `seq`, `server_ts`, `duplicate` | Message committed (or it was a duplicate of a committed one) |
| `send_error` | `req`, `client_msg_id`, `code`, `retryable`, `retry_after_ms` | Send rejected |
| `message` | `message` (same shape as history) | New message in a conversation this user belongs to |
| `conversation_update` | `conversation` (inbox row, full) | Inbox row changed (preview, unread, title, order). Applied by `state_version`. |
| `membership_update` | `conversation_id`, `version`, `change` | Membership changed. Client refreshes metadata or removes the conversation. |
| `receipt_update` | `conversation_id`, `user_id`, `last_read_seq`, `last_delivered_seq` | Read or delivered cursor advanced for a member |
| `typing` | `conversation_id`, `user_id` | Another member is typing. Expires after 5 s. |
| `reconnect` | `after_ms` | Server is draining. Reconnect after the delay. |
| `pong` | none | Reply to `ping` |
| `error` | `code`, `message` | Protocol error (for example, `UNKNOWN_FRAME`) |

Example exchange:

```json
→ {"t": "send", "req": "r-17", "conversation_id": "9f2d...", "client_msg_id": "01JFA0V9M2N3P4Q5R6S7T8U9VA", "body": "hi"}
← {"t": "send_ack", "req": "r-17", "client_msg_id": "01JFA0V9M2N3P4Q5R6S7T8U9VA", "conversation_id": "9f2d...", "message_id": "01JFA0X7ZK3V1W2X9Y8Z7Q6R5S", "seq": 1205, "server_ts": "2026-12-04T05:19:00.123Z", "duplicate": false}
← {"t": "message", "message": {"message_id": "01JFA0XA...", "conversation_id": "9f2d...", "seq": 1206, "sender_id": "c7d2...", "body": "yes", "server_ts": "2026-12-04T05:19:01.004Z", "membership_version": 3, "type": "text", "client_msg_id": "01JFA0XA...", "sender_device_id": "77ab..."}}
```

### 4.5 Ordering on the socket

The socket does not guarantee that frames for different conversations arrive in any particular order relative to each other. Within one conversation, frames from the server are in commit order when they come from the same gateway. Across gateways (multi-device or re-routing), the client must rely on `seq`, not frame order ([06](06-ordering-and-consistency.md)).

### 4.6 Close codes

| Code | Name | Client action |
|------|------|---------------|
| 1000 | Normal | Stop |
| 1001 | Going away (server deploy) | Reconnect with backoff |
| 4001 | `UNAUTHENTICATED` | Refresh token, reconnect |
| 4008 | `RESYNC_REQUIRED` | Reconnect and sync (this is also used for backpressure overflow) |
| 4010 | `DRAINING` | Reconnect after random delay |
| 4426 | `UPGRADE_REQUIRED` | Stop and prompt update |
| 4429 | `TOO_MANY_CONNECTIONS` | Reconnect after long backoff |

## 5. Rate limits

| Scope | Limit | Notes |
|-------|-------|-------|
| Sends per user | 20 per 10 s burst, 300 per minute sustained | Token bucket |
| Sends per conversation (large groups) | 50 per second | Protects the sequencer shard |
| Membership changes per group | 600 per minute | |
| Reads and history requests per user | 600 per minute | |
| Sync requests per device | 1 per 2 s, burst 5 | Clients should coalesce |
| Socket connections per user | 8 devices | Additional devices are rejected with `4429` |

## 6. Event payload contracts

These are the internal events published to Kafka. They are part of the contract between services and are versioned by topic name (`.v1`).

```json
// chat.messages.v1, key = conversation_id
{
  "schema": "chat.message.committed",
  "schema_version": 1,
  "conversation_id": "9f2d...",
  "seq": 1206,
  "bucket": 0,
  "message_id": "01JFA0XA...",
  "sender_id": "c7d2...",
  "sender_device_id": "77ab...",
  "client_msg_id": "01JFA0XA...",
  "type": "text",
  "body": "yes",
  "server_ts": "2026-12-04T05:19:01.004Z",
  "membership_version": 3,
  "system_event_id": null
}
```

```json
// chat.membership.v1, key = conversation_id
{
  "schema": "chat.membership.changed",
  "schema_version": 1,
  "event_id": "b6e0...",
  "conversation_id": "9f2d...",
  "version": 4,
  "action": "removed",
  "user_id": "e8f9...",
  "actor_id": "b1c4...",
  "occurred_at": "2026-12-04T05:20:00.000Z"
}
```

```json
// chat.push.v1, key = user_id
{
  "schema": "chat.push.requested",
  "schema_version": 1,
  "user_id": "d4e5...",
  "conversation_id": "9f2d...",
  "message_id": "01JFA0XA...",
  "sender_display_name": "Ben",
  "preview": "yes",
  "collapse_key": "conv:9f2d...",
  "created_at": "2026-12-04T05:19:01.100Z"
}
```

Payloads never contain access tokens, device secrets, or push tokens. Push tokens are looked up by the push service from the devices table.
