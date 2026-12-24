# PairFinder

**A dual-pane file manager you can teach.** PairFinder is a macOS-first project with a portable Rust core.
The pre-alpha macOS shell includes dual panes and tabs, native preview, folder and text comparison,
Recovery, disk usage and duplicate scans, SSH browsing and transfers, and native SMB connections.

> Keep signed contracts and editable originals together. Group deliveries by client.
> Show me old drafts before moving anything.

The local **Spring Cleaning** preview can propose a client handoff layout from folder purpose,
filenames, and metadata. A configured local model can route a natural-language request into that preview.
Build the shell from the [macOS prototype guide](prototypes/mac-shell/README.md).
The [Windows prototype guide](prototypes/windows-shell/README.md) covers the early local browser and Explorer handoff.
The [Linux prototype guide](prototypes/linux-shell/README.md) covers the GTK browser, desktop handoffs and Recovery.
The [experimental MCP guide](docs/mcp-experimental.md) covers the opt-in developer host.

## First release goals

- Browse local disks and mounted shares with keyboard controls, Space preview and read-only folder comparison.
- Work alongside Finder using default apps, Open With, tags, Share, clipboard and drag and drop.
- Send files to and from a configured SSH host. Offer optional read-only MCP access to selected local folders.
- Use private Safe Delete and recovery history. Keep manual operations fast and review agent-selected changes.
- Track local free-space trends while the app runs. Suggest a folder to review before space runs low.
  Monitoring never changes files.

Manual use works offline. A user-configured model enables additional language features. No PairFinder account is required.
The prototype also includes file version reviews, cold storage, cloud browsing, personal skills,
and a source-linked wiki. See the roadmap for their remaining acceptance checks.

## Project guide

- [Product specification v0.2](docs/specs/spec-v0.2-mvp.md)
- [Requirements and acceptance criteria](docs/requirements/base-requirements.md)
- [Roadmap and issue dependencies](docs/ROADMAP.md)
- [GitHub release tracker](https://github.com/OmniMCP-AI/pairfinder/issues/1)
- [Research and design history](docs/README.md)

## License

PairFinder’s own source code is licensed under the [Apache License, Version 2.0](LICENSE),
which permits commercial use under its terms. Third-party components retain their own
licenses. The release review for bundled components and artwork is tracked in
[issue 2](https://github.com/OmniMCP-AI/pairfinder/issues/2).

PairFinder is an independent project with no affiliation with Apple.
