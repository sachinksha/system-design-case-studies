# 06 — Ordering and Consistency

This document answers the hardest question in the system: **how is the order of messages resolved when two messages are sent or received out of order, or at the same time?** It also covers duplicates, the membership race, and the guarantees we provide.

## 1. The problem, precisely

Consider a conversation with users A, B, and C.

- A and B send messages at the same instant. Which one comes first?
- A's message reaches the server before B's, but B's arrives at C's device first because of routing.
- C is offline, and then reconnects, and receives messages in some order.
- A's client retries a send after a timeout. The server has already committed it.

We need a rule that gives every device the same order, that never changes after it has been shown, and that never depends on information the system cannot trust.

## 2. Options considered

| Option | Idea | Verdict |
|--------|------|---------|
| Client timestamp | Sort by the sender's clock | **Rejected.** Clocks are skewed and can be wrong on purpose. Two devices can disagree forever. Violates C1. |
| Lamport clock per conversation | Each message carries `max(seen) + 1` | Gives causal order, not a total order that all replicas agree on without coordination. Two concurrent messages with the same Lamport value need a tie-break, and the tie-break is the real problem. Adds client complexity. |
| Hybrid logical clock (HLC) | Physical time plus logical counter, assigned by the server | Better than client time. Still needs a single assigner for uniqueness, and it does not give gap-free or contiguous positions. Used for display timestamps only in this design. |
| Global Snowflake IDs | Time-ordered unique IDs from many generators | Unique and roughly sortable across the whole system. Sorting by ID across generators is not causal and has skew. Good for `message_id`, not for ordering. |
| Per-conversation row counter in Postgres | `UPDATE conversations SET last_seq = last_seq + 1 ... RETURNING` per message | Simple and strictly contiguous. Throughput is bounded by one row lock per conversation (about 1–2k/s). A large group at peak can exceed that. Keep as the simplest fallback. |
| **Per-conversation sequencer with leased blocks (chosen)** | Owner shard assigns `seq` from in-memory counters. Blocks of 100 are leased from Postgres with fencing. | Total order per conversation. High throughput per conversation (in-memory). Gaps are bounded and rare. Owner failover is well-defined. |

Decision and rationale are recorded in [ADR-0001](adr/0001-sequence-allocation.md).

## 3. The sequencer

### 3.1 Ownership

- The conversation is mapped to one of 1,024 **shards** by `hash(conversation_id) mod 1024`.
- Each shard is owned by one Message service instance at a time. Ownership is recorded in Postgres (`seq_shards`) with an `epoch` and a `lease_expires_at`.
- The owner renews its lease every 3 seconds. A lease lasts 10 seconds.

### 3.2 Leased blocks

The owner does not write to Postgres per message. It reserves a block of sequence numbers and hands them out from memory.

```text
conversation C has seq_block_end = 300 in Postgres (authoritative)
owner holds local: next = 271, block_end = 300

allocate(C):
    if next > block_end:
        new_end = block_end + 100
        UPDATE conversations c SET seq_block_end = :new_end
          FROM seq_shards s
          WHERE c.conversation_id = :C
            AND c.seq_block_end = :block_end            -- compare-and-set
            AND s.shard_id = c.seq_shard_id
            AND s.owner_instance = :me
            AND s.epoch = :my_epoch                     -- fencing
          RETURNING c.seq_block_end;
        if no row: lost ownership or race -> refresh and retry or return 503
        block_end = new_end
    seq = next
    next = next + 1
    return seq
```

Properties:

- **Uniqueness.** Blocks are disjoint. Compare-and-set on `seq_block_end` ensures no two owners lease the same block, even during failover.
- **Fencing.** A stale owner's epoch no longer matches, so its block allocation fails. It cannot lease new numbers.
- **Cost.** One Postgres write per 100 messages in a conversation. At 70k messages/s overall, this is far below Postgres capacity.
- **Waste on crash.** A crash discards the unused remainder of the owner's block. At most 99 numbers are skipped per crash. Gaps are visible to clients only as "no message with this `seq`" and are handled in §5.

### 3.3 Failover

```text
1. Old owner stops renewing its lease (crash, network partition, GC pause).
2. Lease expires at T + 10 s.
3. New owner acquires the shard: UPDATE seq_shards SET owner=me, epoch=epoch+1
   WHERE shard_id=:s AND lease_expires_at < now().
4. New owner WAITS until T + 10 s + max_write_timeout (2 s), before accepting writes for this shard.
5. New owner resumes allocation. Its first block starts after the last committed block.
```

Step 4 is the important one. An old owner's in-flight writes (already allocated `seq` values) must finish before the new owner hands out numbers. Otherwise a new message could receive a higher `seq` than a message that commits later, which would break the total order. The wait bounds the window. Writes that exceed the timeout fail and are retried by the client, and the retry goes through the new owner (see §6).

The cost of failover is a few seconds of `503` on the affected conversations. Those sends are retried by the client with the same `client_msg_id`.

### 3.4 What gaps look like

Gaps occur when:

- An owner crashes with an unused block remainder (`seq` values never written).
- A send is allocated a `seq` but fails validation later (for example, the dedupe claim hits a conflict). The number is then unused.

To keep gaps invisible in ordering: nothing depends on contiguity for correctness. Clients use `seq` for ordering and use the watermark only to decide when to fetch. Unread counts may be slightly high (§ [04](04-conversation-listing.md) §5.3).

## 4. Simultaneous sends

Two users send at the same time:

```text
t=0 ms   A composes "lunch?"      B composes "meeting moved"
t=5 ms   A sends via gateway 1    B sends via gateway 2
t=12 ms  Owner receives A         Owner receives B
t=12 ms  allocate A -> seq 1041   (A is first to reach the owner)
t=13 ms  allocate B -> seq 1042
t=20 ms  commit A                 commit B
```

Result: every device orders the messages as 1041 (A), then 1042 (B). The rule is simple: **the owner's arrival order decides**. Neither the client clock nor the gateway order matters. If B's clock is earlier than A's, it does not change anything, because B's message still reached the owner second.

For users, this matches expectations: a message sent a few milliseconds later can still appear below another message, and every participant sees the same thing. The sender's own pending message may move from the bottom to its server position after its ack, if another message was committed in between. This is shown as the pending message settling, not as a reorder (see [05](05-messaging-send-receive.md) §2.2).

### 4.1 Same user, two devices

A user sends from a phone and then from a laptop, seconds apart. Both are sent through the same owner. Each carries its own `client_msg_id`, so both are stored. Their order follows owner arrival, which matches the send order in practice because the owner receives frames serially per conversation. The two devices agree on the order because both read from the same sequence.

## 5. Out-of-order arrival at the client

Messages reach a client through two paths: live frames and sync or gap fill. They can arrive in any order.

### 5.1 The timeline rule

```text
timeline(C) = set of messages keyed by message_id, displayed sorted by seq.
watermark(C) = highest seq W such that every seq in (W0, W] that the client has tried to fetch is known.
```

- **Display is sorted by `seq`.** Insertion is by position. An arriving message is placed correctly no matter when it arrives.
- **The watermark is a fetch hint.** It is advanced when the client sees `seq = watermark + 1` in order, or when a fill confirms a range. It never decides what is displayed.
- **Duplicates are dropped by `message_id`.** Insertion is idempotent.

### 5.2 Gap detection and fill

```text
on message M for conversation C:
    if M.seq <= watermark(C):          insert (sorted); done          // late arrival
    if M.seq == watermark(C) + 1:      insert; watermark = M.seq; drain nothing; done
    if M.seq > watermark(C) + 1:       insert (sorted); schedule fill(C) with debounce 250 ms

fill(C):
    after = watermark(C)
    loop:
        page = GET /messages?after_seq=after&limit=200
        insert all page.messages (sorted)
        after = page.last_seq_returned or page.server_last_seq
        if not page.has_more: break
    watermark(C) = max(watermark(C), page.server_last_seq)
```

The fill confirms what the server had committed at the time of the response. A message with a lower `seq` that commits after the response is delivered by the live path, or found by sync. Nothing is lost, because the message is in the user event log for each member. Nothing is shown twice, because insertion is keyed by `message_id`.

### 5.3 Why not block display until gaps are filled?

Blocking would be correct but would hide messages for an unbounded time, because a lease gap may never fill. Gaps are normal. Displaying what is known, in order, is the right behavior. The gap is invisible because there is no message to show.

## 6. Duplicates and idempotency

| Layer | Mechanism | Guarantee |
|-------|-----------|-----------|
| Client send | `client_msg_id` is generated once and reused on every retry | Same logical send maps to one request key |
| Server send | Dedupe record `(sender_id, client_msg_id)` with status and full message | At most one committed message per logical send, even under retries and crashes |
| Storage | Primary key `(conversation_id, bucket, seq)` is fixed by the dedupe record | Re-inserting the same message is an overwrite with identical content |
| Fan-out | Reprocessing creates duplicate user events | At-least-once |
| Client receive | Dedupe by `message_id` | Effectively exactly-once display |

What the client sees on a retry after a timeout: the same `message_id` and `seq` as the original. The `send_ack` is the same. The UI does not show a second message.

Dedupe records have a 7-day TTL. A client outbox entry expires after 72 hours, so a retry always falls within the dedupe window. Beyond that, the user is shown "failed" and must tap retry, which creates a new `client_msg_id` (a deliberate new send).

## 7. Membership consistency

Messages carry the `membership_version` in force when they were committed. Membership is changed by the Conversation service, and the change is applied to the sequence through a system message ([08](08-group-chat.md)). Three rules keep this consistent:

1. **A send is authorized against the membership version it observes.** If the sender was removed before the sequencer commits, the send is rejected with `403 NOT_A_MEMBER`. The sender is not notified of a race with an earlier removal, because the membership cache observes the removal.
2. **A membership change is ordered in the message sequence.** The system message "X was removed" gets a `seq`. Every member sees the removal at the same position in the timeline.
3. **Joining users see history from their join point.** `joined_at_seq` is the `seq` of the "X joined" system message. History before it is not returned to them under the default policy ([08](08-group-chat.md) §4.3).

### 7.1 Staleness bound

The membership cache has a TTL of 5 seconds and is invalidated by `chat.membership.v1` events. A removed member can therefore send one message in the worst case, within the 5 seconds after removal, if the cache has not yet been invalidated and the event is delayed. This is recorded as a consistency trade-off. Strict enforcement would require reading the membership row from Postgres for every send (about 2 ms at p99 with a primary read) and was rejected to keep the send path cheap. Messages sent in this window are visible to the group. They are not hidden after the fact, because the removal does not retroactively rewrite history.

If a product requirement later demands strictness, the check can be moved to the sequencer, which reads a per-conversation membership epoch under the same fence as the block allocation.

## 8. Guarantees

| Guarantee | Provided? | Notes |
|-----------|-----------|-------|
| Total order of committed messages per conversation | Yes | By `seq`. Same on all devices, after sync. |
| No order guarantee across conversations | Correct by design | Not needed. |
| FIFO per sender per conversation | Yes, within one device | The outbox sends one message at a time per conversation (see [07](07-offline-and-sync.md) §4). |
| Causal order across senders | Yes, per conversation | If A sees B's message before sending, A's message gets a higher `seq`. Because the owner assigns `seq` at arrival and A sends after seeing B's message. |
| No acknowledged message lost | Yes | Acked after a quorum commit. Sync is the recovery path. |
| No duplicate displayed | Yes | Dedupe on send and on receive. |
| Eventually identical state on all devices | Yes | Given the sync window (7 days) and the resync procedure. |
| Gap-free `seq` | No | Gaps are possible and expected. Never relied on. |
| Real-time ordering against wall-clock time | No | Only server arrival order at the owner. Not a promise about physical time. |
| Strict removal enforcement | Bounded | 5 s staleness, see §7.1. |

## 9. Testing the guarantees

- **Model checking.** The sequencer and the fencing logic are modeled in TLA+ or PlusCal. Properties checked: uniqueness of `seq` across owners, no committed `seq` below a later committed `seq` in the same conversation after failover.
- **Fault injection.** Random kills of owners during allocation, network partitions between owner and Postgres, and lease expiry during in-flight writes. Asserts the invariants in NFR-7.
- **Invariant checker in production.** A sampled job reads committed messages per conversation and asserts: `seq` strictly increasing by `message_id` order within a conversation, no two messages with the same `(conversation_id, seq)`, and no message above `seq_block_end`.
- **Client property tests.** Random interleavings of live frames, fills, and duplicates. Asserts that the displayed order is sorted by `seq`, has no duplicates, and converges to the server's list.
