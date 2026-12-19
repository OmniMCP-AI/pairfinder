# Documentation

Read in this order when starting on PairFinder.

| Document | What it settles |
| --- | --- |
| [requirements/base-requirements.md](requirements/base-requirements.md) | Numbered requirements PF-101 to PF-702 with acceptance criteria, non-functional requirements, platform route, open decisions |
| [specs/spec-v0.1-mvp.md](specs/spec-v0.1-mvp.md) | MVP problem, solution, 35 user stories, implementation and testing decisions, out of scope |
| [research/ecosystem-survey.md](research/ecosystem-survey.md) | Competitive landscape, the fork-versus-rewrite decision, Beyond Compare survey, cross-platform feasibility |
| [research/naming-and-brand.md](research/naming-and-brand.md) | Name screening, Apple trademark risk and red lines, logo direction |
| [research/original-idea-notes.md](research/original-idea-notes.md) | Where the idea came from and the xplorer2 keep-versus-cut study |
| [ROADMAP.md](ROADMAP.md) | Issue map: what is blocked on a decision, the MVP build order, and dependencies |

## Conventions

- **Requirement IDs are stable.** PF-1xx dual pane, PF-2xx preview, PF-3xx compare and diff, PF-4xx disk,
  PF-5xx AI, PF-6xx plugins, PF-7xx execution layer, NFR-n non-functional. Issues and commits cite them.
- **Priority labels are P0, P1, P2.** P0 is MVP, P1 follows MVP, P2 is deferred and listed as out of scope
  in the spec.
- **Pending decisions are marked, not silently resolved.** Anything flagged pending confirmation must not
  enter a development scope; it is tracked as an issue labelled `question`.
- **Research documents are dated snapshots.** Star counts and licences were measured on 2026-12-18 and are
  not maintained. Decisions that came out of research are restated in the requirements and spec, which are
  the authoritative documents.
