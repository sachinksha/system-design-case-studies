# 12 — Frontend Design

This document covers the web client that renders the two-pane layout from the wireframe: a conversation list on the left and an active thread on the right. The backend contract is in [10](10-api-design.md). The client's sync engine internals are in [09](09-low-level-design.md) §6.

## 1. Layout

The wireframe maps to a responsive two-pane shell. On narrow screens, the panes become routes.

```text
Wide (>= 900 px)
+----------------------+-------------------------------------------+
| InboxPane            | ThreadPane                                |
|  SearchBar (later)   |  ThreadHeader (title, members, status)    |
|  ConversationList    |  ConnectionBanner (when not live)         |
|   - ListItem         |  MessageList (virtualized, reverse)       |
|   - ListItem         |   - DateDivider / SystemMessage           |
|   - ...              |   - MessageBubble                         |
|   (virtualized)      |  JumpToLatest pill                        |
|                      |  Composer (input, send, attach later)     |
+----------------------+-------------------------------------------+

Narrow (< 900 px)
  /            -> InboxPane full screen
  /c/:id       -> ThreadPane full screen with back action
```

## 2. Component tree

```mermaid
flowchart TB
  APP["AppShell"]
  APP --> PROV["Providers (store, db, sync engine, router)"]
  PROV --> LAYOUT["TwoPaneLayout"]
  LAYOUT --> INBOX["InboxPane"]
  LAYOUT --> THREAD["ThreadPane"]
  INBOX --> CONNB["ConnectionBanner"]
  INBOX --> LIST["ConversationList (virtualized)"]
  LIST --> ITEM["ConversationListItem (memo)"]
  THREAD --> HDR["ThreadHeader"]
  THREAD --> MLIST["MessageList (virtualized, reverse)"]
  MLIST --> DIV["DateDivider"]
  MLIST --> SYS["SystemMessage"]
  MLIST --> BUB["MessageBubble (memo)"]
  BUB --> STATUS["MessageStatus"]
  THREAD --> JUMP["JumpToLatest"]
  THREAD --> COMP["Composer"]
  HDR --> GINFO["GroupInfoPanel (drawer)"]
  GINFO --> MEMBERS["MemberList"]
  GINFO --> ADDM["AddMembersDialog"]
```

## 3. Component responsibilities

| Component | Responsibility | Data it reads | Events it emits |
|-----------|----------------|---------------|-----------------|
| `AppShell` | Boot sequence: open local DB, restore session, start sync engine | Auth state | None |
| `TwoPaneLayout` | Responsive layout. Decides wide or narrow mode. | Viewport | None |
| `InboxPane` | Owns list state and paging trigger | Inbox order and items | Load next page |
| `ConnectionBanner` | Shows "Connecting…", "Offline. Messages will send when you reconnect.", "Syncing…" | Connection state | Retry now |
| `ConversationList` | Virtualized list, keyboard navigation | Inbox order | Select conversation |
| `ConversationListItem` | Title, avatar, preview, time, unread badge, muted and pinned icons | One inbox item (selector) | Click |
| `ThreadPane` | Loads timeline for the active conversation, handles scroll state | Timeline for active ID | Load older, mark read |
| `ThreadHeader` | Title, member summary, back button (narrow) | Conversation metadata | Open group info |
| `MessageList` | Virtualized reverse list, scroll anchoring, new-message handling | Timeline order and messages | Request older page, report visible range |
| `MessageBubble` | Renders one message: body, time, status, sender for groups | One message (selector) | Retry (for failed) |
| `MessageStatus` | Clock, tick, double tick, blue ticks, failed icon | Message status | Retry |
| `Composer` | Text input, Enter to send, Shift+Enter for newline, draft persistence | Draft (per conversation) | Send |
| `JumpToLatest` | Floating button when scrolled up and new messages arrived | Unread-below count | Scroll to bottom |
| `GroupInfoPanel` | Members, roles, rename, add, leave | Metadata, membership | Membership actions |

## 4. State management

Three layers, each with one job.

| Layer | Tool | Holds | Why |
|-------|------|-------|-----|
| Server-synced entities | Normalized store (Zustand with `immer`) | Inbox items, conversations, messages, timelines, outbox view | Single source for the UI. Keyed maps avoid list-wide re-renders. |
| Persistence | Dexie (IndexedDB) | Everything in the store that must survive reload, plus outbox and cursors | Offline-first (see [07](07-offline-and-sync.md)) |
| Ephemeral UI | React state and small stores | Scroll position, focus, menus, drafts before save | Not shared, not persisted |

The sync engine is not a React component. It is a plain TypeScript class that writes into the store and the database. React subscribes to the store. This keeps the sync logic testable without rendering.

### 4.1 Store slices

```ts
type ClientStore = {
  session: { userId: string; deviceId: string; status: 'anonymous' | 'authenticated' };
  connection: { state: ConnectionState; lastLiveAt?: number };
  inbox: { order: string[]; hasMore: boolean; nextCursor?: string; loading: boolean };
  conversations: Record<string, Conversation>;      // metadata + caller state
  timelines: Record<string, Timeline>;              // see 09 section 6.3
  outbox: Record<string, OutboxItem>;               // keyed by clientMsgId
  ui: { activeConversationId?: string; groupPanelOpen: boolean; drafts: Record<string, string> };
};
```

Selectors:

```ts
const selectInboxItem = (id: string) => (s: ClientStore) => toInboxItem(s.conversations[id], s.inbox);
const selectTimelineOrder = (id: string) => (s: ClientStore) => s.timelines[id]?.order ?? EMPTY;
const selectMessage = (convId: string, key: string) => (s: ClientStore) => s.timelines[convId]?.messages[key];
```

Components subscribe with `useStore(selectX(id), shallow)`. A message update in conversation A changes only the selectors for A's messages, so the list and other threads do not re-render.

### 4.2 Concurrency with React

- Socket frames are batched per animation frame. The sync engine collects frames and writes once per frame. This avoids one render per frame during a burst.
- Store updates from the sync engine use `startTransition` for non-urgent work (inbox reorders, older page loads). Urgent work (the user's own send) is not in a transition, so it renders immediately.
- The composer's input is never part of a transition. Typing must not lag.

## 5. Rendering the message list

### 5.1 Reverse virtualization

The message list is a reverse list: the newest message is at the bottom, and history grows upwards.

- Use `@tanstack/react-virtual` with dynamic measurement. Bubble heights vary with text length and wrapping.
- Keep the first render anchored to the bottom.
- When older messages are prepended, keep the visible message in place by measuring the height delta and adjusting the scroll offset. Do this in a layout effect, before paint.
- Load older messages when the top of the list is within one screen height. Requests are deduplicated.

### 5.2 Scroll states

| State | Behavior |
|-------|----------|
| At bottom | New messages append and the view follows. |
| Scrolled up | Position is kept. A "new messages" pill appears with the count of messages below the viewport. Clicking it scrolls to the bottom. |
| Loading older | A spinner at the top. Position is kept by anchoring. |
| Opening a conversation | Render the cached window immediately. Fetch the latest page. If the cached window is stale, replace only the rows that differ. Scroll to the bottom on first paint. |

### 5.3 Date dividers and grouping

- Consecutive messages from the same sender within 2 minutes are grouped. Only the first shows the sender name (groups) and the avatar.
- Date dividers are inserted between messages on different calendar days in the user's local time zone.
- System messages render as centered, muted rows.
- Grouping and dividers are computed in a selector from the sorted order, so they are never stored.

### 5.4 Row heights and performance

- Bubble components are memoized by `messageId` and a `version` of the message (status changes bump it). Message bodies are not re-parsed on each render. Links are detected once per message and cached.
- Images and media (later) reserve space with an explicit aspect ratio to avoid layout shifts.
- Budget: a new message renders in under 16 ms on a mid-range device. A list of 10,000 loaded messages scrolls at 60 fps because only about 30 bubbles are mounted.

## 6. The composer

- Enter sends. Shift+Enter inserts a newline. On mobile, the send button is used.
- Drafts are saved per conversation in IndexedDB after 500 ms of inactivity. Switching conversations keeps each draft.
- The send action is synchronous from the user's perspective: the message is in the timeline before the network call starts.
- Maximum length is enforced as the user types: a counter appears at 3,500 characters and the send is disabled above 4,000.
- Typing indicator: the composer emits `typing` at most every 3 seconds while the input changes.
- Paste sanitization: plain text only in v1.

## 7. Connection and sync UI

| Connection state | Banner | Composer | Behavior |
|------------------|--------|----------|----------|
| Live | None | Enabled | Normal |
| Connecting or syncing | "Connecting…" (only after 2 seconds) | Enabled | Sends queue in the outbox |
| Offline | "Offline. Messages will send when you reconnect." | Enabled | Sends queue |
| Resyncing | "Updating…" (non-blocking) | Enabled | Cached data stays visible |
| Failed (e.g. auth) | "Sign in again" | Disabled after the outbox is saved | Prompt re-authentication |

Banners appear with a delay so that brief reconnects do not flash.

## 8. Accessibility

- The inbox is a `listbox` with `option` items. Arrow keys move the selection. Enter opens the conversation.
- The thread is a `log` region (`role="log"`, `aria-live="polite"`). New messages are announced without interrupting the user's current action. Messages the user sent are not announced.
- Status icons have text alternatives ("Sent", "Delivered", "Read", "Failed to send. Retry").
- Focus moves to the composer when a conversation opens (wide and narrow).
- Colors meet WCAG 2.2 AA contrast. Unread state is conveyed by text and icon, not color alone.
- Reduced-motion users get no smooth scroll and no animated pills.
- Timestamps are real `<time>` elements with the full date in `datetime`.

## 9. Internationalization

- All strings are in message catalogs. System messages are rendered from the structured `system` object, not from stored text.
- Dates and times use `Intl.DateTimeFormat` with the user's locale and time zone.
- Right-to-left layout is supported by logical CSS properties (`margin-inline-start`, not `margin-left`).
- Message bodies are displayed with `dir="auto"` so mixed-direction text renders correctly.
- Text segmentation for the character count uses `Intl.Segmenter` (grapheme clusters), not `string.length`.

## 10. Folder structure (web app)

```text
apps/web/
  index.html
  vite.config.ts
  src/
    main.tsx                         # bootstrap: DB open, session, engine start
    app/
      AppShell.tsx
      providers/                     # store, db, engine, router providers
      routes.tsx
      layout/
        TwoPaneLayout.tsx
        useViewportMode.ts
    features/
      inbox/
        InboxPane.tsx
        ConversationList.tsx
        ConversationListItem.tsx
        useInboxPaging.ts
        inbox.selectors.ts
      thread/
        ThreadPane.tsx
        ThreadHeader.tsx
        MessageList.tsx
        MessageBubble.tsx
        MessageStatus.tsx
        SystemMessage.tsx
        DateDivider.tsx
        JumpToLatest.tsx
        useThreadScroll.ts
        useTimelineWindow.ts
        thread.selectors.ts
        grouping.ts                  # pure functions: group, divide
      composer/
        Composer.tsx
        useDraft.ts
        useTypingEmitter.ts
        limits.ts
      groups/
        GroupInfoPanel.tsx
        MemberList.tsx
        AddMembersDialog.tsx
        RenameDialog.tsx
      connection/
        ConnectionBanner.tsx
        connection.selectors.ts
    sync/                            # plain TypeScript, no React imports
      engine/
        SyncEngine.ts
        ConnectionManager.ts         # WebSocket lifecycle, backoff, pings
        FrameBatcher.ts              # per animation frame batching
      outbox/
        OutboxManager.ts
      timeline/
        TimelineManager.ts           # sorted insert, watermarks
        GapFiller.ts
      cursors/
        CursorManager.ts             # user_seq, read and delivered cursors
      protocol/
        frames.ts                    # client and server frame types, decoders
        errors.ts
    store/
      index.ts                       # Zustand store creation
      slices/
        session.ts
        connection.ts
        inbox.ts
        conversations.ts
        timelines.ts
        outbox.ts
        ui.ts
    persistence/
      db.ts                          # Dexie schema and versioning
      repositories/
        timelineRepo.ts
        inboxRepo.ts
        outboxRepo.ts
        cursorRepo.ts
      migrations.ts
    api/
      client.ts                      # fetch wrapper: auth, problem+json, retries
      conversations.ts
      messages.ts
      sync.ts
      generated/                     # types generated from OpenAPI (optional)
    shared/
      ids/ulid.ts
      time/format.ts
      text/segment.ts                # grapheme-aware length
      ui/                            # design system primitives (Button, Avatar, Icon)
      a11y/announce.ts
    test/
      fixtures/
      fakes/                         # FakeSocket, FakeRestApi, InMemoryDb
  tests/
    unit/
    component/
    e2e/
```

Rules that keep this structure healthy:

- `sync/` and `persistence/` never import from React. The UI imports from `store/` and `sync/` only through the public interfaces.
- `features/` folders are owned by a feature, and cross-feature imports go through `shared/` or the store.
- Pure logic (grouping, ordering, cursor math) lives in `.ts` files with no DOM, so it can be unit-tested in Node.

## 11. Testing the client

| Level | What | Tool | Example |
|-------|------|------|---------|
| Unit | Sorted insert, watermarks, grouping, ULID, cursor math | Vitest | Random insertions always produce sorted, deduplicated order |
| Property | Interleavings of frames, fills, duplicates | fast-check | Final order equals server order for any delivery permutation |
| Engine integration | `SyncEngine` with `FakeSocket`, `FakeRestApi`, and `fake-indexeddb` | Vitest | Offline send, reconnect, flush, ack, no duplicate |
| Component | Virtualized list behavior, scroll anchoring | Testing Library and Vitest browser mode | Prepending older messages keeps the anchor in place |
| End to end | Two browser contexts against a staging backend | Playwright | Message sent in one context appears in the other within 1 s. Offline in one context, then online, shows the message in order. |
| Performance | Scroll and render budgets | Playwright tracing and a budget file in CI | 10,000 messages at 60 fps |
| Accessibility | Automated and manual screen reader checks | axe-core in CI, manual with NVDA and VoiceOver | Log region announces incoming messages |

The fake socket can script any delivery order, including duplicate and late frames, which makes the ordering guarantees testable without a network.
