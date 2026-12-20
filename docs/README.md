# PairFinder documentation

Start with the [v0.2 specification](specs/spec-v0.2-mvp.md) and the
[release tracker](https://github.com/OmniMCP-AI/pairfinder/issues/1).

| Document | Use it for |
| --- | --- |
| [Requirements](requirements/base-requirements.md) | Stable PF and NFR identifiers, priorities, acceptance outcomes and issue links |
| [macOS prototype](../prototypes/mac-shell/README.md) | Build and try the current native app |
| [Source-linked wiki topics](source-wiki.md) | Preview and publish a cited Obsidian Markdown topic |
| [Roadmap](ROADMAP.md) | MVP boundaries, build order, dependencies and future choices |
| [Skill ecosystems](research/skill-ecosystems.md) | GitHub skills, marketplaces, CLI candidates and reuse considerations |
| [Ecosystem survey](research/ecosystem-survey.md) | File managers, comparison tools and cross-platform alternatives |
| [Specialized comparison](research/specialized-comparison.md) | Current image, PDF and JSON comparisons and paths for evaluating other formats |
| [Naming and brand](research/naming-and-brand.md) | Historical screening notes and logo direction |
| [Original idea](research/original-idea-notes.md) | Initial product goals and xplorer2 feature study |
| [Archived v0.1](specs/spec-v0.1-mvp.md) | Original 35 stories and earlier design assumptions |

## Reading the tracker

P0 is the first release, P1 is follow-up work and P2 is longer-term exploration.
A priority never grants permission to run an agent. The issues define work and evidence.
The v0.2 spec and requirements supersede earlier product proposals in the research notes.

The Windows CI job exercises core listing and creation, ZIP previews, free-space
history, browser copies and restart Recovery. The Windows desktop checklist and
the recorded Ubuntu Xfce results are in the [Windows guide](../prototypes/windows-shell/README.md)
and [Linux guide](../prototypes/linux-shell/README.md).

## Distribution inventory

Apache-2.0 is the proposed project license. The owner's decision and the final
release notice review are tracked in [issue #2](https://github.com/OmniMCP-AI/pairfinder/issues/2).

| Component | Included in the current build or source tree |
| --- | --- |
| macOS app | The build script packages the Swift shell and PairFinder Rust helpers. The Swift package has no external package dependencies. Its native frameworks come from macOS. |
| Rust crates | An offline Cargo metadata inventory for Apple Silicon on 2026-12-21 resolved 87 third-party packages with defaults and 128 with all features, including MCP. Every resolved package declared a license expression. The metadata includes MIT, Apache-2.0, Unicode-3.0, Zlib, Unlicense, CC0, MIT-0, and LLVM exception alternatives or terms. Generate the final inventory from the exact release build. |
| Runtime tools | SSH, textutil and gzip are supplied by the host. Ollama, its models, rclone and Graphify are separate installations. The macOS build bundles none of those tools or models. |
| Skills and brand | The built-in Spring Cleaning workflow ships as PairFinder code. The source tree includes three logo concepts under `assets/brand`. The macOS build does not package those image files. Review any imported skill and its declared provenance and terms separately before distribution. |
| Desktop prototypes | The Linux shell uses the system GTK and PyGObject packages. The Windows shell uses the .NET Windows desktop framework. Inventory those runtimes separately if a future installer bundles them. |

The local experience and connections to user-supplied providers remain free in
the product plan. Managed sync, hosted AI, and team services are optional future
offerings. [Distribution scope](specs/spec-v0.2-mvp.md#8-distribution-and-open-decisions)
