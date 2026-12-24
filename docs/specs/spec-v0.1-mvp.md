# PairFinder Spec v0.1 — macOS Dual-Pane AI-Native File Manager (MVP)

**Archived.** [Version 0.2](spec-v0.2-mvp.md) supersedes this draft, including its Trash,
MCP access, comparison, automation and release assumptions.

Consolidated from the product conversation, the
[base requirements](../requirements/base-requirements.md) and the
[ecosystem survey](../research/ecosystem-survey.md).

## Problem Statement

Managing files on macOS forces people across several tools that do not talk to each other. Finder
has no dual pane, so two directories cannot be compared and synchronized side by side. Confirming
what a file contains requires launching the app that owns it. When the disk fills up, a separate
cleanup utility is needed to find large and duplicate files. Turning a repeated file habit into an
automation means writing scripts or buying a rules app. And asking an AI to organize files means
settling for closed-source, paid software.

## Solution

PairFinder: an open-source, AI-native dual-pane file manager, macOS first, with a Rust core. Two
panes side by side, Space for quick preview, folder compare with difference marking and a
deliberate sync wizard, plus disk-usage and duplicate insight. AI reads and writes through an
embedded MCP server, where every write goes through propose, confirm, execute and undo. Any user can
generate a declarative plugin — a menu item plus a command template — in natural language, with no
development experience. The interface stays minimal: AI appears only as one suggestion strip and one
confirmation sheet, and is quiet by default.

## User Stories

1. As a power user coming from Total Commander or xplorer2, I want two side-by-side panes with independent directory history, so that I can move files between locations without hunting through Finder windows.
2. As a keyboard user, I want to switch pane focus and operate everything by shortcuts, so that file work stays fast.
3. As a multitasker, I want named tabs holding two-pane layouts, so that I can keep recurring workspaces (for example "photos to backup") and restore them after relaunch.
4. As a user, I want copy, move, rename and delete to work in batches with progress, so that large operations do not feel like a black box.
5. As a cautious user, I want every deletion to go to Trash with undo, so that a slip of the key never destroys data.
6. As a user of huge directories, I want listing, sorting and thumbnails to run off the UI thread, so that a 100,000-file folder never freezes the window.
7. As an archiver, I want to open a zip like a folder, so that I can grab one file without extracting everything.
8. As a user deciding what to open, I want quick preview on Space for text, images, PDF and media metadata, so that I can judge content without launching apps.
9. As a minimalism lover, I want the preview panel to toggle away, so that the default layout stays two clean columns.
10. As a reviewer of two directories, I want pane compare marking Unique, Newer, Older and Differs, so that I see exactly what diverges between them.
11. As a reviewer, I want to configure the modification-time tolerance, so that FAT and exFAT clock skew does not create noise.
12. As a developer, I want a side-by-side text diff for selected files, so that I can inspect content differences without leaving the manager.
13. As a cautious user, I want huge and binary files in the diff view to be truncated with a clear notice, so that diffing never locks up.
14. As a syncer, I want an explicit Sync wizard separate from Compare, so that "compare" never pretends it synchronized anything.
15. As a syncer, I want to pick which differing files to copy during the wizard, so that synchronization is deliberate, not blind.
16. As a disk-space-hunted user, I want continuous subfolder size stats while browsing, so that I always know where weight lives.
17. As a visual cleaner, I want a treemap of disk usage with drill-down, so that I find space hogs like Disk Inventory X but faster.
18. As a cleaner, I want duplicate detection by size and sampled content hash, so that real duplicates are found without reading every byte.
19. As a Mac user, I want hard links and Finder aliases never flagged as duplicates wrongly, so that cleanup suggestions stay trustworthy.
20. As a cleaner, I want AI to explain why it suggests deleting a file and what the risk is, so that I can decide with understanding, not by size alone.
21. As a cautious user, I want deletion suggestions to be suggestion-only, so that the app never deletes anything without my confirmation and never touches system directories.
22. As an AI user, I want PairFinder to expose an MCP server with list, search, du, find-duplicates and preview, so that any MCP client can browse and understand my files.
23. As an AI user, I want AI write actions to appear as a proposal sheet I approve, so that no external model can modify files behind my back.
24. As an AI user, I want to undo an approved AI action with Cmd+Z, so that mistakes are recoverable.
25. As a busy user, I want a natural-language bar that answers "find invoices from last month", so that I get a result list instead of a scripted search form.
26. As a quiet-software lover, I want AI to stay invisible until it has something to say, so that the app never nags.
27. As a non-programmer, I want to describe a repeated file task in words such as "rename screenshots by date", so that PairFinder generates a plugin — menu item plus command template — without any code.
28. As a non-programmer, I want to preview exactly what a generated plugin will run before enabling it, so that I trust one-click activation.
29. As a tinkerer, I want plugins as declarative manifest files in a folder with hot reload, so that adding a feature needs no compile step.
30. As a security-minded user, I want the shell execution layer to run against a restricted allowlist with parameterized templates, so that AI-generated commands cannot do arbitrary damage.
31. As a curious user, I want the app to show the exact command before running it, so that I can edit or refuse.
32. As a privacy-minded user, I want file contents to stay local by default, so that only explicit AI calls leave the machine.
33. As a future Windows or Linux user, I want the engine built as a platform-neutral core, so that the same product can come to my OS later.
34. As an open-source contributor, I want a permissive license and a clean core-versus-UI split, so that I can fork and extend without viral obligations.
35. As the product owner, I want the icon to avoid any Finder look-alike — no smiley, no Apple-blue gradient, no magnifier — so that the project stays clear of Apple trade-dress risk.

## Implementation Decisions

- **Architecture.** A platform-neutral Rust core crate covering listing, compare, diff, disk usage,
  dedupe, plugin manifest parsing, the MCP server and shell proposals, plus a macOS shell on top. The
  UI approach (self-rendered versus iced versus Slint) is resolved by one spike; see Further Notes.
- **Performance contract.** Cold start under 1.5s; a 100,000-file directory opens in under 1s without
  freezing the UI; no file operation runs on the UI thread. Arke's public performance narrative is the
  benchmark.
- **Compare semantics.** Folder compare operates on the two panes' existing listings and marks Unique,
  Newer, Older and Differs. The modification-time tolerance is configurable. Directories with the same
  name compare as equal without recursion, aligned with Arke compare semantics. Text diff builds on the
  `similar` crate.
- **Compare is not sync.** Compare and synchronize are two independent verbs. Synchronization is a
  wizard: select differences, select direction, confirm, execute. Naming must never blur them into a
  "one-click sync" — the xplorer2 lesson.
- **Deduplication.** Group by size first, then a sampled hash, then a full hash where needed. Hard
  links (same inode) and macOS aliases are excluded from duplicate results.
- **AI layer.** An embedded MCP server. Read-only tools are callable freely. Every write tool routes
  through a propose, confirm-sheet, execute, undoable state machine, with undo implemented by replaying
  an operation log in reverse. External model APIs are the default; file contents do not leave the
  machine. A local model is a configuration option.
- **Plugin model.** A plugin is a declarative manifest — menu item, parameters, command template, icon,
  confirmation level — dropped into a plugin directory and hot-loaded. The natural-language flow is: the
  user describes an outcome, AI generates the manifest, a sandboxed preview shows the command, one click
  enables it. Destructive commands always require confirmation.
- **Execution layer.** One restricted shell executor. macOS uses zsh. Command templates are
  parameterized rather than string-concatenated, guarded by an allowlist and a confirmation gate.
- **Safety.** Deletions always go to Trash. A protection list covers system directories. AI never
  deletes automatically.
- **License.** Apache-2.0 proposed, chosen to avoid the AGPL viral effect seen in Arke. Pending the
  owner's confirmation.
- **Brand.** The name is PairFinder. The logo direction is version 2: a dark tile with two symmetric
  rounded rectangles separated by a cyan light seam. Icon and copy follow the three Apple
  look-alike red lines in [naming and brand](../research/naming-and-brand.md#three-red-lines).
- **Platform route.** MVP is macOS, Apple silicon first. Windows and Linux are phases 2 and 3, with
  Windows shell namespace and freedesktop concerns specced separately at that time.

## Testing Decisions

- **Single test seam: the core crate's public API.** All behaviour tests run through that seam against
  temporary filesystem fixtures — synthetic directory trees, controlled modification times, hard links,
  aliases, archives. Internal implementation details are not tested; external behaviour is: listing
  order and metadata, compare marking results, diff truncation behaviour, duplicate grouping and false
  positives, disk-usage totals, plugin manifest parsing and command rendering, MCP tool inputs and
  outputs, and proposal state-machine transitions.
- **Shell executor tests** assert the command string that would be run and the allow-or-refuse decision,
  not real side effects. Real execution is smoke-tested only on small fixtures.
- **Undo tests** execute an approved action, call undo, and assert the filesystem returns to its snapshot.
- **UI** has no unit tests. A manual smoke checklist runs before each release: preview, pane focus
  switching, confirmation sheet, Cmd+Z.
- **Performance tests** keep the 100,000-file listing benchmark and UI-thread responsiveness as regression
  gates. Core-level benchmarks run in CI.
- There is no existing codebase to mirror. This is a new repository, so the test harness is established
  alongside the first core feature.

## Out of Scope

- The scrap-container concept, macro systems, and skin or appearance option forests
- Shred, split and join, and deep binary tooling
- Porting the Windows WCX, WDX and WLX plugin model
- Three-way merge (P2) and Miller columns (optional, later)
- Built-in local model inference (configuring an external local model does not count as built-in)
- Windows and Linux shells (separate specs)
- Finder extensions such as a Quick Look provider or services menu, decided after MVP feedback

## Further Notes

- **Requirement mapping.** This spec covers all P0 and P1 items PF-101 through PF-702 in the
  [base requirements](../requirements/base-requirements.md). P2 items — three-way merge and MCP-tool
  plugins — are out of scope.
- **Pending the owner (blocking issue publication):** (1) license; (2) GUI spike outcome; (3)
  confirmation of the single core test seam; (4) publication target. The `pairfinder` repository is now
  created under the `OmniMCP-AI` organization and name screening has passed, so this spec's user stories
  are published as issues in that repository.
- **Naming, trademark and logo decisions and their sources** are in
  [naming and brand](../research/naming-and-brand.md).
