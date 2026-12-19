# Roadmap and Issue Map

Issue numbers refer to this repository. Priorities are the `p0`, `p1` and `p2` labels; dispatch
eligibility is the `ready-for-agent` and `ready-for-human` labels.

## Blocked: decisions needed first

| Issue | Decision | Blocks |
| --- | --- | --- |
| #2 | License, Apache-2.0 proposed | `LICENSE` file, crates.io publish, contributor terms |
| #3 | GUI toolkit, resolved by a spike | All pane, preview and diff UI: #7 to #15 |
| #4 | AI model policy | The privacy wording and the model client boundary in #18 to #21 |
| #5 | Confirm the single core test seam and the P0/P1 split | Whether UI work is hand-verified, and the priority of #13 to #15 and #22 |

## MVP: macOS (P0)

Build order follows dependencies, not numbering.

| Order | Issue | Scope | Requires |
| --- | --- | --- | --- |
| 1 | #6 | Core crate scaffold, filesystem fixture harness, CI gate | — |
| 2 | #10 | Off-thread IO, 100k-file performance gate | #6, #3 |
| 3 | #7 | Dual panes, independent history, keyboard focus | #6, #3, #10 |
| 4 | #9 | File operations, Trash, undo journal | #6, #10 |
| 5 | #8 | Named tabs, session restore | #7 |
| 6 | #12 | Quick preview on Space | #7 |
| 7 | #11 | Archives as folders | #6, #12 |
| 8 | #13 | Pane compare, Unique/Newer/Older/Differs | #7, #10 |
| 9 | #14 | Side-by-side text diff with truncation guards | #6, #13 |
| 10 | #15 | Sync wizard, separate verb from compare | #9, #13 |
| 11 | #19 | Embedded MCP server, read-only tools | #6, #10 |
| 12 | #20 | Proposal gate: propose, confirm, execute, undo | #9, #19 |
| 13 | #21 | Natural-language bar within the interface budget | #19, #20 |

The MVP is the smallest set that keeps the safety story intact: once #20 ships, every AI write path
routes through the gate, and no capability may bypass it.

## After MVP (P1)

| Issue | Scope | Requires |
| --- | --- | --- |
| #23 | Restricted shell executor: allowlist, argv templates, preview | #6 |
| #22 | Declarative hot-loaded plugins, generated from natural language | #20, #23 |
| #16 | Continuous subtree sizes, treemap drill-down | #6, #10 |
| #17 | Duplicate detection by size and sampled hash | #16 |
| #18 | AI cleanup advice, suggestion-only | #17, #20 |
| #25 | Refine the mark, clear it for use | — |

#23 is a precondition for #22, not a companion: the shell executor and the proposal gate are the two
mechanisms the plugin safety story rests on.

## Deferred (P2)

- #24 covers three-way merge (PF-304) and MCP-tool plugins (PF-604), plus the other explicit deferrals.

## Later platforms

Windows and Linux are separate efforts, each needing its own spec, because the hard part is the platform
shell layer rather than the GUI framework. See the
[cross-platform survey](research/ecosystem-survey.md#cross-platform-feasibility). The constraint that
keeps this affordable is #6's rule that `pairfinder-core` compiles with no macOS-only imports.
