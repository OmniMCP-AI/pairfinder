# PairFinder

**An open-source, AI-native dual-pane file manager for macOS, built on a Rust core.**

PairFinder puts two file panes side by side, adds instant preview, folder compare and a
deliberate sync wizard, disk-usage and duplicate analysis, and lets any MCP client —
or you, in plain language — work with your files. New capabilities do not require a
developer: describe a repeated file task in words and PairFinder generates a plugin
(a menu item plus a parameterized command template) that you preview and enable in one click.

> **Status:** pre-alpha. Requirements, MVP spec and issue map are published; implementation has not
> started. Four product decisions listed in [docs/ROADMAP.md](docs/ROADMAP.md) block the first code.
> Work is tracked in [issues](https://github.com/OmniMCP-AI/pairfinder/issues).

## Why

File work on macOS currently means juggling several tools that do not talk to each other:

- Finder has no dual pane, so you cannot compare or synchronize two directories side by side.
- Checking what a file contains means launching the app that owns it.
- Reclaiming disk space means opening a separate cleanup utility to find large or duplicate files.
- Automating a repeated file habit means writing scripts or buying a rules app.
- Asking an AI to organize files means closed-source, paid software with no agent interface.

PairFinder is one open-source tool that covers all of it, with AI as a first-class citizen
rather than a bolt-on feature.

## What it does

| Area | Capability |
| --- | --- |
| Dual-pane browsing | Two independent panes with own history, named tabs holding two-pane layouts, keyboard-first focus switching |
| File operations | Batch copy / move / rename / delete with progress and undo; every delete goes to Trash |
| Quick preview | Space to preview text, images, PDF and media metadata without launching apps; panel toggles away |
| Compare and diff | Pane compare marking Unique / Newer / Older / Differs, configurable modification-time tolerance, side-by-side text diff with truncation guards |
| Sync wizard | Explicit, separate from compare: pick differing files, pick direction, confirm, execute |
| Disk insight | Continuous subfolder sizes while browsing, drill-down treemap, duplicate detection by size plus sampled content hash |
| AI layer | Embedded MCP server (read-only tools open; write tools gated), natural-language bar, AI appears only as a suggestion strip and a confirmation sheet |
| Plugins | Declarative manifest files in a folder, hot-reloaded, no compile step; generated from a plain-language description |
| Execution layer | One restricted shell executor: allowlisted, parameterized command templates, always shown before running |

Performance targets: cold start under 1.5s, a 100,000-file directory opens in under 1s with a
responsive UI, and no file operation runs on the UI thread.

## How it behaves

- **Suggestion-only AI.** AI proposes, you approve. A write action appears as a proposal sheet;
  nothing touches disk before you confirm, and an approved action is undoable with Cmd+Z.
- **Nothing destructive is automatic.** Deletions always go to Trash, system directories are on a
  protection list, and AI never deletes on its own.
- **Local by default.** File contents stay on your machine; only explicit AI calls leave it, and a
  local model is a configuration option.
- **Quiet by default.** AI stays invisible until it has something worth saying. No second settings
  surface, no nagging.
- **Compare is not sync.** They are two separate verbs. "Synchronize" never means "mark as
  synchronized" — a naming trap we deliberately avoid.

## Architecture

```
pairfinder core (platform-neutral Rust crate)
  listing · compare · diff · disk usage · dedupe
  plugin manifest parsing · MCP server · shell proposal
        |
        v
  macOS shell (pane UI, Quick Look, Trash, Finder integration)
        |
   Phase 2: Windows   Phase 3: Linux (freedesktop)
```

The core holds all behaviour and is the single test seam: everything is verified through its
public API against temporary filesystem fixtures. UI has no unit tests, only a manual smoke
check before release.

## Roadmap

| Phase | Platform | Scope |
| --- | --- | --- |
| MVP | macOS (Apple silicon first) | Dual panes, preview, compare and sync wizard, AI confirmation gate, plugins, MCP server |
| Phase 2 | Windows | Shell namespace, Recycle Bin semantics, PowerShell execution |
| Phase 3 | Linux | freedesktop: Trash, UDisks2, FileManager1 D-Bus, MIME |

## Documentation

- [Base requirements](docs/requirements/base-requirements.md) — numbered requirements with acceptance criteria and open decisions
- [Spec v0.1 (MVP)](docs/specs/spec-v0.1-mvp.md) — problem, solution, user stories, implementation and testing decisions
- [Ecosystem survey](docs/research/ecosystem-survey.md) — competitive landscape, fork-versus-rewrite decision, cross-platform feasibility
- [Naming and brand](docs/research/naming-and-brand.md) — name screening, Apple trademark risk assessment, logo direction
- [Original idea notes](docs/research/original-idea-notes.md) — source of the product idea and the xplorer2 feature study

## Contributing

The portable Rust core can be tested with `cargo test` from the repository root. Its
directory listing returns direct children in native filename order, with paths and metadata;
directory read errors are returned to the caller and per-entry metadata errors stay with the
entry. Symlinks are listed without following them. The tests use disposable directories,
controlled timestamps and permission checks; CI runs them on Linux and macOS.

The native shell can call `pairfinder_core::list_directory` through a small platform adapter:
pass the selected filesystem path to the core, then map each entry and any I/O error into the
shell's presentation model. Keep native UI and OS handoffs in that adapter or shell, outside the
portable core.

Start with [docs/ROADMAP.md](docs/ROADMAP.md) to see what is unblocked, then the spec. The core/UI split is deliberate: behaviour changes belong in
the core crate so they become testable and portable to other platforms.

Open decisions that block implementation are tracked as issues labelled `question` and
`ready-for-human`: the [license](https://github.com/OmniMCP-AI/pairfinder/issues/2), the
[GUI toolkit](https://github.com/OmniMCP-AI/pairfinder/issues/3), the
[AI model policy](https://github.com/OmniMCP-AI/pairfinder/issues/4), and
[confirmation of the test seam and priority split](https://github.com/OmniMCP-AI/pairfinder/issues/5).
Issues labelled `ready-for-agent` have a goal, boundaries and acceptance criteria clear enough to
implement.

## License

Apache-2.0 is proposed, chosen to avoid the copyleft obligations that make an AGPL base hard to
build a permissive product on. **License is pending final confirmation by the project owner** and
is not yet declared in this repository. See
[docs/research/ecosystem-survey.md](docs/research/ecosystem-survey.md#fork-versus-rewrite).

## Trademarks

macOS and Finder are trademarks of Apple Inc. PairFinder is an independent open-source project and
is not affiliated with, endorsed by, or sponsored by Apple. Icon and copy deliberately avoid any
Finder look-alike; see [docs/research/naming-and-brand.md](docs/research/naming-and-brand.md).
