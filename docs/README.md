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

## Local integration checks

The P0–P2 draft at `edc031b` passed the following checks on an Apple M4
Mac mini running macOS 27.3.1 with Swift 6.4 and Rust 1.98.0.

| Command | Result |
| --- | --- |
| `swift test --package-path prototypes/mac-shell` | 59 passed |
| `cargo test --offline --locked --features experimental-mcp` | 362 passed, 4 ignored |
| `python3 -B -m unittest discover -s tests -p test_verify_release_zip.py` | 20 passed |

The four opt-in Rust tests also passed in a separate run at `1959e3b`.
Three exercised a separate disposable APFS volume with
`PAIRFINDER_ARCHIVE_TEST_VOLUME` set. They checked retirement and Recovery
restore, cancellation during reverification, and preservation of originals
when an archive or its evidence became unavailable or changed. The fourth
kept a valid selection open through the real five-minute approval deadline.
The worker exited without moving a source file or writing a journal.
The APFS image was detached and the fixture directory removed.

The [release tracker](https://github.com/OmniMCP-AI/pairfinder/issues/1)
records the remaining live and distribution checks.

## Distribution inventory

The project owner approved [Apache-2.0](../LICENSE) for PairFinder's own source code.
The final distribution artifact and third-party notice review are tracked in
[issue #2](https://github.com/OmniMCP-AI/pairfinder/issues/2).

| Component | Included in the current build or source tree |
| --- | --- |
| macOS app | The default build packages the Swift shell, the app icon and 18 Rust helpers. The Swift package uses macOS system frameworks. The opt-in release candidate includes the compiler runtime notice for its pinned public source. |
| Rust crates | The macOS packager checks the compiled dependency inventory against the bundled Cargo notices. Release candidate builds also require matching Rust toolchain notices. Generate the final inventory from the exact release build. |
| Runtime tools | SSH, textutil and gzip are supplied by the host. Ollama, its models, the standalone rclone CLI and Graphify are separate installations. The optional Drive helper links Go modules, including rclone, and carries their notices when bundled. |
| Skills and brand | Spring Cleaning ships as PairFinder code. The packaged icon uses the selected v2 artwork. Review the provenance and terms of any imported skill or asset before distribution. |
| Desktop prototypes | The Linux shell uses the system GTK and PyGObject packages. The Windows shell uses the .NET Windows desktop framework. Inventory those runtimes separately if a future installer bundles them. |

The Drive-enabled release candidate was built, signed ad hoc and checked against
its notice inventory. [Hosted macOS 27 package audit](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50918025370/job/157179337296)

The local experience and connections to user-supplied providers remain free in
the product plan. Managed sync, hosted AI, and team services are optional future
offerings. [Distribution scope](specs/spec-v0.2-mvp.md#8-distribution-and-open-decisions)
