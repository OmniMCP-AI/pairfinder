# PairFinder Base Requirements (v0.1)

Status: draft. Requirements marked **pending confirmation** must not enter the development scope.
Source: voice-recorded idea notes (see [original idea notes](../research/original-idea-notes.md))
and the December 2026 ecosystem survey (see [ecosystem survey](../research/ecosystem-survey.md)).

Every requirement carries an ID. Acceptance criteria are testable statements, not aspirations.

## 1. Positioning

**One sentence:** an open-source, AI-native dual-pane file manager, macOS first, Rust core, where
anyone can add a capability by talking to the AI.

Benchmarked against, feature by feature:

- **xplorer2 / Commander One** — dual-pane shell
- **Beyond Compare** — folder compare and content diff
- **Disk Inventory X / OmniDiskSweep** — disk cleanup
- **Folia / Tandem** — AI agent driven, both closed-source; we take their interaction model and
  reject their licensing

Differentiators: open source, AI-native with MCP as a first-class interface, zero-barrier plugins,
cross-platform Rust core.

Competitive note: the "Rust + macOS + dual pane" combination is already partly occupied by
rustyfiles, so we do not compete on it. See
[ecosystem survey §3](../research/ecosystem-survey.md#the-gap-we-are-not-filling).

## 2. Target users and core scenarios

| ID | Scenario | Current pain |
| --- | --- | --- |
| S1 | Move, compare and synchronize files between two directories | Finder has no side-by-side compare |
| S2 | See what a file contains before deciding to open it | Requires launching the owning app |
| S3 | Disk is full; find large and duplicate files | Requires switching between several tools |
| S4 | Automate a repeated file operation habit | Requires scripting or buying a rules app |
| S5 | Ask an AI in natural language to organize files | Existing tools are closed-source or expose no agent interface |

## 3. Functional requirements

### 3.1 Dual-pane browsing (P0, skeleton)

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-101 | Two side-by-side panes with keyboard focus switching | Independent directories and independent history per pane; Tab and arrow keys switch focus |
| PF-102 | Tabs hold multiple two-pane layouts | Tabs are named; the previous session is restored on relaunch |
| PF-103 | Standard operations: copy, move, delete, rename, create | Deletes go to Trash and are recoverable; batch operations show progress and support undo |
| PF-104 | All operations asynchronous; the UI never freezes | A 100,000-file directory opens in under 1s; an unreachable network share does not block scrolling |
| PF-105 | Archives browsable as folders | Opening a zip does not extract it; contents are navigable |

### 3.2 Quick preview (P0)

Source: idea notes, "quick preview of items for speed".

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-201 | Preview on selection: text, images, PDF, audio and video metadata | Space opens preview; changing the selection refreshes immediately |
| PF-202 | Preview panel collapses and expands | Shortcut toggles it; the default layout does not reserve space for it |

### 3.3 Compare and diff (P0, benchmarked against Beyond Compare)

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-301 | Pane compare marking Unique / Newer / Older / Differs | Semantics aligned with Arke `compare.rs`; modification-time tolerance is configurable |
| PF-302 | Side-by-side text content diff | Built on the `similar` crate; oversized files are truncated with a clear notice |
| PF-303 | Copy and sync wizard between differing files | Compare and Sync are two distinct verbs; no "one-click sync" ambiguity (the xplorer2 lesson) |
| PF-304 | Three-way merge (**P2, deferred**) | Not in MVP |

### 3.4 Disk cleanup (P1, benchmarked against Disk Inventory X / OmniDiskSweep)

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-401 | Folder sizes and subtree breakdown | Subdirectory sizes shown continuously without blocking browsing |
| PF-402 | Treemap disk visualization | Modelled on diskInventory-NG and Spacie; supports drill-down |
| PF-403 | Duplicate detection by size plus sampled content hash | Under 30s for 100,000 files; hard links and Finder aliases are not false positives |
| PF-404 | AI deletion advice explaining reason and risk | Suggestion-only; every deletion needs confirmation; system directories untouched by default |

### 3.5 AI-native layer (P0, core differentiator)

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-501 | Embedded MCP server exposing read-only tools: list, search, du, find_duplicates, preview | Any MCP client (Claude, Cursor, and similar) connects and calls them |
| PF-502 | Write operations follow propose, confirm, execute, undo | The proposal renders as a confirmation sheet; nothing is written before confirmation; Cmd+Z reverts after execution |
| PF-503 | Natural-language entry for search, organization and large-file explanation | "Find invoices from last month" returns a result list rather than acting on files |
| PF-504 | Minimal interface: AI appears only as a suggestion strip and a confirmation sheet | No second settings surface; quiet by default |

### 3.6 Zero-barrier plugins (P1, core differentiator)

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-601 | A plugin is a declarative manifest: menu item, shell command template, parameters | No compilation; placing the file in the plugin directory hot-loads it |
| PF-602 | Plugins generated from natural language | The user describes the task, AI generates the manifest, the user previews it, one click enables it |
| PF-603 | Shell execution layer with a restricted allowlist and a confirmation gate | Destructive commands require confirmation; templates are parameterized, never string-concatenated |
| PF-604 | MCP-tool plugins (**P2, deferred**) | A plugin exposes its own tools to external AI clients |

### 3.7 Execution layer (P1)

Source: project owner's request to use a Linux-style shell CLI as the execution layer.

| ID | Requirement | Acceptance criteria |
| --- | --- | --- |
| PF-701 | All AI- and plugin-generated operations route through the restricted shell executor | macOS uses zsh by default; Windows uses PowerShell in phase 2 |
| PF-702 | The exact command is shown before execution | The user can see, edit and refuse it |

## 4. Non-functional requirements

| ID | Requirement | Standard |
| --- | --- | --- |
| NFR-1 | Open-source license | Apache-2.0 or MIT proposed; AGPL rejected to avoid viral obligations. **Pending confirmation** |
| NFR-2 | Performance | Cold start under 1.5s; 100,000-file directories without UI freezes (PF-104) |
| NFR-3 | Privacy | File contents never uploaded by default; AI calls configurable to a local model. **Pending confirmation** |
| NFR-4 | Safety | Deletions go to Trash; AI never deletes automatically; system directory protection list |
| NFR-5 | Brand compliance | Icon must not imitate Finder (no smiley, no Apple-blue gradient, no magnifier); copy must not imply an Apple product. See [naming and brand](../research/naming-and-brand.md) |

## 5. Platform scope and route

| Phase | Platform | Notes |
| --- | --- | --- |
| MVP | macOS, Apple silicon first | Dual panes, preview, compare, AI confirmation gate, Finder integration (Quick Look, tags) |
| Phase 2 | Windows | Shell namespace, Recycle Bin semantics |
| Phase 3 | Linux | freedesktop: Trash, UDisks2, FileManager1 D-Bus, MIME; hyprfiles as a reference |

Architecture constraint: the core (listing, compare, diff, disk usage, dedupe, plugin loading, MCP
server) is a platform-neutral Rust crate. The GUI toolkit (self-rendered versus iced versus Slint)
**requires a spike**.

## 6. Explicitly out of scope for MVP

Based on the ecosystem survey and the owner's requirement for a very simple interface:

- Scrap-container concept, macro systems, and large option forests for appearance
- Shred, split and join, deep binary tooling
- A 1:1 port of the Windows plugin universe (WCX, WDX, WLX)
- Miller columns as a default alongside dual panes (may return as an option)
- Three-way merge; built-in local model inference

## 7. Decisions pending the project owner

1. **License (NFR-1):** Apache-2.0 versus MIT versus GPL-3.0
2. **AI model policy (NFR-3):** external API only, local model allowed, or both
3. **GUI toolkit:** self-rendered versus iced versus Slint, resolved by a spike
4. **Priority split:** confirm compare in P0 and plugins in P1
5. **Naming and domain:** parifinder.com registration and the `pairfinder` GitHub org. Repo skeleton now exists at `OmniMCP-AI/pairfinder`

## 8. Related documents

- [Original idea notes](../research/original-idea-notes.md) — voice notes and the xplorer2 study
- [Ecosystem survey](../research/ecosystem-survey.md) — competitors, fork decision, cross-platform feasibility
- [Naming and brand](../research/naming-and-brand.md) — screening, Apple risk, logo
- [Spec v0.1 (MVP)](../specs/spec-v0.1-mvp.md)
- Competitor references for behaviour: Arke (compare semantics), rustyfiles (preview and archives),
  Double Commander (syncdirs), WinMerge and meld (diff interaction), Folia and Tandem (AI
  confirmation gate), diskInventory-NG and Spacie (treemap)
