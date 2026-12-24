# PairFinder roadmap v0.2

[Release tracker #1](https://github.com/OmniMCP-AI/pairfinder/issues/1) · [Specification](specs/spec-v0.2-mvp.md) · [Requirements](requirements/base-requirements.md)

**First milestone.** A Mac user can tell PairFinder the purpose of one folder, adjust the
proposed tree, apply a few changes and undo them after restart. When space runs low, a quiet
suggestion brings them back to the same workflow. See the [acceptance example](specs/spec-v0.2-mvp.md#release-fixture).

The three GitHub milestones group 58 tickets under [#1](https://github.com/OmniMCP-AI/pairfinder/issues/1). Only P0 gates the first release.
The tables show direct blockers. Choose an open `ready-for-agent` issue whose blockers are complete.
Owner decisions and manual acceptance use `ready-for-human`.

## [P0 · First usable macOS release](https://github.com/OmniMCP-AI/pairfinder/milestone/1)

Start with the native prototype and a portable listing. The UI and model choices can proceed in parallel. Final review of the bundled components and their notices gates distribution. Use the client handoff fixture for the release check.

| Issue | Deliverable | Requirements | Blocked by |
| --- | --- | --- | --- |
| [#2](https://github.com/OmniMCP-AI/pairfinder/issues/2) | Distribution terms | NFR-1 | — |
| [#3](https://github.com/OmniMCP-AI/pairfinder/issues/3) | Choose the Mac shell | NFR-2, NFR-6 | — |
| [#4](https://github.com/OmniMCP-AI/pairfinder/issues/4) | Model and data boundary | NFR-3 | — |
| [#6](https://github.com/OmniMCP-AI/pairfinder/issues/6) | List a real directory | NFR-6, NFR-7 | — |
| [#7](https://github.com/OmniMCP-AI/pairfinder/issues/7) | Navigate two panes | PF-101 | #3, #6 |
| [#9](https://github.com/OmniMCP-AI/pairfinder/issues/9) | Change files and undo | PF-103, PF-106 | #7 |
| [#40](https://github.com/OmniMCP-AI/pairfinder/issues/40) | Safe Delete and restore | PF-103, PF-106, NFR-4 | #9 |
| [#10](https://github.com/OmniMCP-AI/pairfinder/issues/10) | Stay responsive on slow storage | PF-104, NFR-2 | #7 |
| [#12](https://github.com/OmniMCP-AI/pairfinder/issues/12) | Preview with Space | PF-201, PF-202 | #7 |
| [#28](https://github.com/OmniMCP-AI/pairfinder/issues/28) | Open and share with Mac apps | PF-801 | #7 |
| [#41](https://github.com/OmniMCP-AI/pairfinder/issues/41) | Transfer with Finder | PF-802 | #9 |
| [#42](https://github.com/OmniMCP-AI/pairfinder/issues/42) | Round-trip Finder tags | PF-801 | #9 |
| [#26](https://github.com/OmniMCP-AI/pairfinder/issues/26) | Remember a folder purpose | PF-505 | #7 |
| [#21](https://github.com/OmniMCP-AI/pairfinder/issues/21) | Search or organize in plain language | PF-503, PF-504 | #4, #7 |
| [#27](https://github.com/OmniMCP-AI/pairfinder/issues/27) | Preview Spring Cleaning | PF-505, PF-506 | #21, #26, #12 |
| [#20](https://github.com/OmniMCP-AI/pairfinder/issues/20) | Approve and recover the plan | PF-502, PF-506, NFR-4 | #42, #27 |
| [#39](https://github.com/OmniMCP-AI/pairfinder/issues/39) | Warn about falling free space | PF-407 | #7 |
| [#43](https://github.com/OmniMCP-AI/pairfinder/issues/43) | Turn warnings into useful reviews | PF-407 | #39, #27 |
| [#13](https://github.com/OmniMCP-AI/pairfinder/issues/13) | Compare local folder trees | PF-301 | #7 |
| [#19](https://github.com/OmniMCP-AI/pairfinder/issues/19) | Read a granted folder over MCP | PF-501, NFR-3 | #6 |
| [#29](https://github.com/OmniMCP-AI/pairfinder/issues/29) | Browse and copy over SSH | PF-901 | #9 |
| [#5](https://github.com/OmniMCP-AI/pairfinder/issues/5) | Mac release acceptance | NFR-7 | #10, #28, #40, #41, #20, #43, #13, #19, #29 |

## [P1 · Reuse, storage and integration](https://github.com/OmniMCP-AI/pairfinder/milestone/2)

After the first workflow, expand in independent steps. Adopt existing tools, reuse a saved skill, verify an archive and add one cloud provider alongside direct SMB access.

| Issue | Deliverable | Requirements | Blocked by |
| --- | --- | --- | --- |
| [#25](https://github.com/OmniMCP-AI/pairfinder/issues/25) | Review the selected icon | NFR-5 | — |
| [#8](https://github.com/OmniMCP-AI/pairfinder/issues/8) | Restore named workspaces | PF-102 | #7 |
| [#44](https://github.com/OmniMCP-AI/pairfinder/issues/44) | Organize tab groups | PF-102 | #8 |
| [#11](https://github.com/OmniMCP-AI/pairfinder/issues/11) | Browse ZIP contents | PF-105 | #9, #12 |
| [#14](https://github.com/OmniMCP-AI/pairfinder/issues/14) | Inspect a text difference | PF-302 | #13 |
| [#15](https://github.com/OmniMCP-AI/pairfinder/issues/15) | Copy selected differences | PF-303 | #9, #13 |
| [#16](https://github.com/OmniMCP-AI/pairfinder/issues/16) | Explore disk usage | PF-401, PF-402 | #7 |
| [#17](https://github.com/OmniMCP-AI/pairfinder/issues/17) | Find byte-identical files | PF-403 | #7 |
| [#18](https://github.com/OmniMCP-AI/pairfinder/issues/18) | Personalize cleanup advice | PF-404, PF-407 | #16, #17, #43 |
| [#45](https://github.com/OmniMCP-AI/pairfinder/issues/45) | Expose disk tools over MCP | PF-501 | #16, #17, #19 |
| [#23](https://github.com/OmniMCP-AI/pairfinder/issues/23) | Find an installed CLI for a task | PF-603, PF-701, PF-702 | #7 |
| [#46](https://github.com/OmniMCP-AI/pairfinder/issues/46) | Run a CLI on a protected copy | PF-603, PF-702 | #23, #20 |
| [#22](https://github.com/OmniMCP-AI/pairfinder/issues/22) | Save a workflow as a skill | PF-601, PF-602 | #20 |
| [#47](https://github.com/OmniMCP-AI/pairfinder/issues/47) | Import a reviewed skill | PF-601, PF-602 | #22, #23 |
| [#30](https://github.com/OmniMCP-AI/pairfinder/issues/30) | Connect an SMB share | PF-902, PF-903 | #9, #12 |
| [#48](https://github.com/OmniMCP-AI/pairfinder/issues/48) | Connect a cloud team drive | PF-902, PF-903 | #9, #12 |
| [#49](https://github.com/OmniMCP-AI/pairfinder/issues/49) | Send files between providers | PF-903 | #30, #48 |
| [#31](https://github.com/OmniMCP-AI/pairfinder/issues/31) | Archive and restore a selection | PF-405 | #9 |
| [#32](https://github.com/OmniMCP-AI/pairfinder/issues/32) | Group photo and video variants | PF-406 | #7 |
| [#50](https://github.com/OmniMCP-AI/pairfinder/issues/50) | Trace document revisions | PF-406 | #12, #21 |
| [#34](https://github.com/OmniMCP-AI/pairfinder/issues/34) | Learn from confirmed corrections | PF-507 | #20 |
| [#51](https://github.com/OmniMCP-AI/pairfinder/issues/51) | Save tag collections | PF-508 | #42 |
| [#36](https://github.com/OmniMCP-AI/pairfinder/issues/36) | Invoke PairFinder from the desktop | PF-803 | #28, #13 |
| [#52](https://github.com/OmniMCP-AI/pairfinder/issues/52) | Customize menus and presets | PF-804 | #28, #21 |
| [#53](https://github.com/OmniMCP-AI/pairfinder/issues/53) | Send To and contextual commands | PF-803 | #29, #36 |

## [P2 · Advanced workflows and platforms](https://github.com/OmniMCP-AI/pairfinder/milestone/3)

Start each advanced capability with a single working example. Prioritize Windows before Linux while keeping the porting work independent.

| Issue | Deliverable | Requirements | Blocked by |
| --- | --- | --- | --- |
| [#24](https://github.com/OmniMCP-AI/pairfinder/issues/24) | Resolve a three-way text conflict | PF-304 | #14 |
| [#54](https://github.com/OmniMCP-AI/pairfinder/issues/54) | Compare a specialized file pair | PF-304 | #13 |
| [#33](https://github.com/OmniMCP-AI/pairfinder/issues/33) | Build a source-linked wiki | PF-509 | #26, #4 |
| [#55](https://github.com/OmniMCP-AI/pairfinder/issues/55) | Ask a folder a question | PF-509 | #33, #21 |
| [#35](https://github.com/OmniMCP-AI/pairfinder/issues/35) | Teach a new interface feature | PF-605, PF-606 | #22, #23 |
| [#37](https://github.com/OmniMCP-AI/pairfinder/issues/37) | Delegate to an external agent | PF-510 | #19, #20 |
| [#56](https://github.com/OmniMCP-AI/pairfinder/issues/56) | Publish a skill as an MCP tool | PF-604 | #19, #22 |
| [#57](https://github.com/OmniMCP-AI/pairfinder/issues/57) | Schedule an approved workflow | PF-510 | #22 |
| [#58](https://github.com/OmniMCP-AI/pairfinder/issues/58) | Repeat a saved sync safely | PF-304 | #15, #57 |
| [#38](https://github.com/OmniMCP-AI/pairfinder/issues/38) | Validate Windows shell behavior | PF-805 | #9 |
| [#59](https://github.com/OmniMCP-AI/pairfinder/issues/59) | Validate Linux desktop behavior | PF-805 | #9 |

## Expansion choices

- **Storage.** Try direct SMB and one personal or team cloud drive first. Evaluate existing providers
  such as rclone. Further candidates include SFTP editing, WebDAV, Google Shared Drives, OneDrive,
  SharePoint, Dropbox, Box, iCloud where supported, Nextcloud and object storage. Validate each
  provider's metadata, permissions, copy, recovery and sharing behavior before advertising it.
- **Skills.** Begin with Spring Cleaning. Consider invoice sorting, photo curation, document
  history, download cleanup, research extraction, backup auditing and migration as shareable recipes.
  See the [skill ecosystem review](research/skill-ecosystems.md). Skip a custom registry,
  starter-kit infrastructure and mandatory Git hosting for now.
- **Platform.** Prioritize Apple silicon. Add Windows, then Linux, as separate shell efforts.
  Defer advanced plugin hosting, automatic updates and custom layouts until real workflows need them.
- **Business.** Keep local features, profiles and user-supplied connections free. Validate demand
  before building hosted sync, hosted inference, managed team policy, audit or support services.

## Explicit exclusions

No permanent deletion, unattended purging, format, shred or wipe. No mandatory cloud account.
The MVP excludes scheduled writes, third-party code execution, a hosted marketplace, bundled
model inference, background agents, three-way merge and custom system-wide preview providers.
