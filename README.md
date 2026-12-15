# System Design Case Studies

A collection of system design problems solved in depth. Each problem is written as a self-contained case study: problem statement, assumptions, requirements, architecture, low-level design, APIs, data model, workflows, failure handling, and recorded decisions.

Every problem lives under `problems/` in its own numbered folder and follows the same structure (see `templates/problem-template.md`), so solutions stay comparable and easy to extend.

## Index

| # | Problem | Status | Key ideas |
|---|---------|--------|-----------|
| 01 | [Chat system (1:1 and group messaging)](problems/01-chat-system/README.md) | Draft v1 | Per-conversation server sequence via leased blocks, hybrid fan-out, per-user sync log for offline catch-up, gap-aware client timeline |

## Repository layout

```text
system-design-case-studies/
├── README.md                       # this file
├── templates/
│   └── problem-template.md         # section template for every new case study
└── problems/
    └── 01-chat-system/
        ├── README.md               # entry point, TL;DR, glossary, reading order
        ├── 01-problem-and-assumptions.md
        ├── 02-requirements.md
        ├── 03-high-level-design.md
        ├── 04-conversation-listing.md
        ├── 05-messaging-send-receive.md
        ├── 06-ordering-and-consistency.md
        ├── 07-offline-and-sync.md
        ├── 08-group-chat.md
        ├── 09-low-level-design.md
        ├── 10-api-design.md
        ├── 11-database-design.md
        ├── 12-frontend-design.md
        ├── 13-workflows.md
        ├── 14-reliability-security-observability.md
        ├── 15-extensions-and-roadmap.md
        ├── 16-implementation-structure.md
        ├── adr/
        │   ├── 0001-sequence-allocation.md
        │   ├── 0002-message-storage.md
        │   ├── 0003-hybrid-fan-out.md
        │   └── 0004-sync-via-user-event-log.md
        └── schema/
            ├── postgres.sql
            └── cassandra.cql
```

## Conventions

- **Numbered documents.** Read them in order. Later documents reference earlier ones by number.
- **Explicit assumptions.** Every number is an estimate, and every estimate states its inputs.
- **Diagrams as code.** Diagrams use Mermaid so they render on GitHub and diff cleanly.
- **Decisions as ADRs.** Any decision that a reasonable engineer could have made differently gets an ADR in `adr/`.
- **Identifiers.** Requirements are `FR-*` (functional) and `NFR-*` (non-functional). Assumptions are `A*`, decision criteria are `C*`, workflows are `WF-*`.
- **Schema files are real.** `schema/*.sql` and `schema/*.cql` are meant to be applied to a test database, not just read.

## Adding a new problem

1. Copy `templates/problem-template.md` into `problems/NN-your-problem/README.md`.
2. Split the sections into numbered documents as the problem needs.
3. Add a row to the index table above.

## Getting started

```bash
cd system-design-case-studies
git init
git add .
git commit -m "Initial commit: chat system case study"
```

## Support

If this is useful to you, you can [support the developer on Ko-fi](https://ko-fi.com/sachinkiranshah). It's entirely optional and doesn't unlock anything.

## License

All rights reserved. You're welcome to read and learn from these notes; please don't copy or republish them. Short quotations with a link back are fine. See [LICENSE](LICENSE).
