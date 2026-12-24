# PairFinder requirements v0.2

Read the [product specification](../specs/spec-v0.2-mvp.md) for the end-to-end scenario and the
[roadmap](../ROADMAP.md) for dependencies. P0 is the first macOS release. P1 follows the first
complete workflow. P2 covers independent extensions and ports. The numbers identify requirements
across versions. The linked issues contain the test cases.

## 1. User outcomes

| Scenario | User goal | Primary requirements |
| --- | --- | --- |
| S1 | Move files between two locations and check differences before synchronizing. | PF-101, PF-103, PF-301–303, PF-901–903 |
| S2 | Decide what to open, share or hand off to another app. | PF-201–202, PF-801–805 |
| S3 | Stay ahead of a full disk and preserve valuable material. | PF-401–407 |
| S4 | Describe a repeated task and turn it into a reusable capability. | PF-601–606, PF-701–702 |
| S5 | Explain a folder's purpose, refine a proposal and undo the result. | PF-106, PF-501–508 |
| S6 | Retrieve knowledge and related versions across authorized sources. | PF-406, PF-508–510 |

## 2. Product principles

1. **Human agency.** Follow precise human instructions under the user's permissions.
2. **Speed.** Keep routine interaction fast, keyboard-friendly and free of unnecessary dialogs.
3. **Quiet protection.** Retain history and recovery data with low overhead.
4. **Proportional safeguards.** Increase review as consequences or agent discretion increase.
5. **Earned trust.** Only users can increase delegated authority.
6. **Progressive complexity.** Offer simple defaults and reveal detail on demand.
7. **Self-extension.** Let users teach new workflows through conversation without a rebuild.
8. **Reuse.** Evaluate existing open tools and skills before adding custom machinery.
9. **Extensibility.** Use the same supported extension surfaces for built-in and personal features.
10. **Local ownership.** Keep files, preferences and workflows under the user's control.
11. **Sustainable operation.** Charge for optional services while keeping local use free.
12. **Location transparency.** Keep familiar operations consistent and disclose remote limits.
13. **Native coexistence.** Honor OS defaults, third-party apps and user conventions.

## 3. Functional requirements

### 3.1 Browsing and recovery

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-101 | P0 | Browse two independent locations with separate histories, visible focus, keyboard navigation and usable mounted volumes. | [#7](https://github.com/OmniMCP-AI/pairfinder/issues/7) |
| PF-102 | P1 | Restore named pane pairs and filters. Search, pin, group and reopen tabs or whole groups. Preserve manual choices during organization. | [#8](https://github.com/OmniMCP-AI/pairfinder/issues/8), [#44](https://github.com/OmniMCP-AI/pairfinder/issues/44) |
| PF-103 | P0 | Create, copy, move, rename and Safe Delete single or multiple entries with progress, cancel, conflict handling and per-entry results. | [#9](https://github.com/OmniMCP-AI/pairfinder/issues/9), [#40](https://github.com/OmniMCP-AI/pairfinder/issues/40) |
| PF-104 | P0 | Stream listings, sorting and thumbnails off the UI thread. Switching panes remains responsive during an unavailable share. | [#10](https://github.com/OmniMCP-AI/pairfinder/issues/10) |
| PF-105 | P1 | Browse ZIP contents, preview or copy one member, and report corruption without bulk extraction. | [#11](https://github.com/OmniMCP-AI/pairfinder/issues/11) |
| PF-106 | P0 | Journal completed steps. Recover privately, undo a batch or item after restart, preserve later edits and make storage limits visible. No permanent delete. | [#9](https://github.com/OmniMCP-AI/pairfinder/issues/9), [#40](https://github.com/OmniMCP-AI/pairfinder/issues/40) |

### 3.2 Quick preview

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-201 | P0 | Space previews text, images, PDFs and audio/video metadata. Follow selection, cancel stale work and fall back to metadata. | [#12](https://github.com/OmniMCP-AI/pairfinder/issues/12) |
| PF-202 | P0 | Collapse preview by shortcut and restore full pane width. Reserve no idle space. | [#12](https://github.com/OmniMCP-AI/pairfinder/issues/12) |

### 3.3 Compare, diff and sync

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-301 | P0 | Mark Unique only after the other side is complete. Compare type and size, then timestamps with tolerance. Support explicit recursion and byte verification. Distinguish unchecked, unreadable, changed and verified equal. | [#13](https://github.com/OmniMCP-AI/pairfinder/issues/13) |
| PF-302 | P1 | Align two text files side by side. Bound huge lines, mark truncation and handle binary data safely. | [#14](https://github.com/OmniMCP-AI/pairfinder/issues/14) |
| PF-303 | P1 | Start Sync separately. Select entries, rules and direction, review changes, revalidate, copy and undo. Save reusable pairs. | [#15](https://github.com/OmniMCP-AI/pairfinder/issues/15) |
| PF-304 | P2 | Explore three-way conflict resolution, image, PDF, Word, spreadsheet and structured comparisons and recurring sync. | [#24](https://github.com/OmniMCP-AI/pairfinder/issues/24), [#54](https://github.com/OmniMCP-AI/pairfinder/issues/54), [#58](https://github.com/OmniMCP-AI/pairfinder/issues/58) |

### 3.4 Disk health and curation

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-401 | P1 | Show progressive subtree sizes and growth by folder with permission gaps, cycle handling and hard-link accounting. | [#16](https://github.com/OmniMCP-AI/pairfinder/issues/16) |
| PF-402 | P1 | Drill into a usage treemap and return to the previous level without blocking browsing. | [#16](https://github.com/OmniMCP-AI/pairfinder/issues/16) |
| PF-403 | P1 | Group by size and sampled content, verify full matches and exclude same-file hard links and aliases. Target under 30 seconds for 100,000 files on a documented fixture. | [#17](https://github.com/OmniMCP-AI/pairfinder/issues/17) |
| PF-404 | P1 | Explain likely value, risk, replaceability and actual reclaimable space. Respect protected paths and personal choices. Suggestions alone never change files. | [#18](https://github.com/OmniMCP-AI/pairfinder/issues/18) |
| PF-405 | P1 | Archive verified copies with original structure and a searchable offline catalog. Restore selected files or trees. Never retire originals after incomplete verification. | [#31](https://github.com/OmniMCP-AI/pairfinder/issues/31) |
| PF-406 | P1 | Group related images, video encodings, edits, exports and probable document revisions. Show evidence, uncertainty and reasons to keep multiple versions. | [#32](https://github.com/OmniMCP-AI/pairfinder/issues/32), [#50](https://github.com/OmniMCP-AI/pairfinder/issues/50) |
| PF-407 | P0 | Sample local free space while running. Warn on a low reserve or sustained decline, use permitted review history, respect snooze and opt-out, and open a read-only cleanup plan. | [#18](https://github.com/OmniMCP-AI/pairfinder/issues/18), [#39](https://github.com/OmniMCP-AI/pairfinder/issues/39), [#43](https://github.com/OmniMCP-AI/pairfinder/issues/43) |

### 3.5 Agent and folder purpose

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-501 | P0 | Offer opt-in, bounded MCP list, search and preview within granted local roots. Expose disk and duplicate tools only when their engines ship. | [#19](https://github.com/OmniMCP-AI/pairfinder/issues/19), [#45](https://github.com/OmniMCP-AI/pairfinder/issues/45) |
| PF-502 | P0 | Preview discretionary writes, bind approval to the reviewed steps, revalidate, protect prior state, execute and support grouped undo. Decline and timeout leave sources untouched. | [#20](https://github.com/OmniMCP-AI/pairfinder/issues/20) |
| PF-503 | P0 | Distinguish search, explanation, explicit commands and delegated organization. Search returns results. Organization drafts a plan. | [#21](https://github.com/OmniMCP-AI/pairfinder/issues/21) |
| PF-504 | P0 | Keep the default interface quiet with an optional suggestion strip and review sheet. Manual work needs no AI credentials. | [#21](https://github.com/OmniMCP-AI/pairfinder/issues/21) |
| PF-505 | P0 | Set, infer, correct, inherit and forget a folder purpose. Show its scope and exceptions. Persist only confirmed intent. | [#26](https://github.com/OmniMCP-AI/pairfinder/issues/26), [#27](https://github.com/OmniMCP-AI/pairfinder/issues/27) |
| PF-506 | P0 | Ship Spring Cleaning as a built-in skill. Browse current and proposed trees side by side, refine by conversation and apply selected steps. Distinguish misplaced, missing, uncertain and inaccessible material. | [#20](https://github.com/OmniMCP-AI/pairfinder/issues/20), [#27](https://github.com/OmniMCP-AI/pairfinder/issues/27) |
| PF-507 | P1 | Learn from confirmed corrections. Provide editable memory, principles and opt-in workflow suggestions with dismissal, reset and no automatic privilege increase. | [#34](https://github.com/OmniMCP-AI/pairfinder/issues/34) |
| PF-508 | P1 | Use tags and colors for saved, dynamic collections spanning accessible volumes. Avoid links, extra copies and silent membership changes when a drive goes offline. | [#51](https://github.com/OmniMCP-AI/pairfinder/issues/51) |
| PF-509 | P2 | Generate a separate Obsidian Markdown wiki from approved sources. Support cited questions, Graphify-assisted relationships, incremental refresh and manual edits. | [#33](https://github.com/OmniMCP-AI/pairfinder/issues/33), [#55](https://github.com/OmniMCP-AI/pairfinder/issues/55) |
| PF-510 | P2 | Connect compatible agent harnesses in both directions. Add approved schedules and events with history, revocation and global pause. | [#37](https://github.com/OmniMCP-AI/pairfinder/issues/37), [#57](https://github.com/OmniMCP-AI/pairfinder/issues/57) |

### 3.6 Skills and plugins

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-601 | P1 | Load a portable skill folder with SKILL.md, inputs, tool needs and optional menu entries. Report invalid definitions without disrupting other skills. | [#22](https://github.com/OmniMCP-AI/pairfinder/issues/22), [#47](https://github.com/OmniMCP-AI/pairfinder/issues/47) |
| PF-602 | P1 | Convert a successful workflow or description into a previewable skill. Test on samples, enable explicitly, share without private state and retain simple rollback. | [#22](https://github.com/OmniMCP-AI/pairfinder/issues/22), [#47](https://github.com/OmniMCP-AI/pairfinder/issues/47) |
| PF-603 | P1 | Check capability, executable, arguments, file scope and permissions for every external operation. Stage writers on copies when needed and reject unsafe steps. | [#23](https://github.com/OmniMCP-AI/pairfinder/issues/23), [#46](https://github.com/OmniMCP-AI/pairfinder/issues/46) |
| PF-604 | P2 | Expose reviewed extension tools over MCP with explicit grants and the same approval policy as built-ins. | [#56](https://github.com/OmniMCP-AI/pairfinder/issues/56) |
| PF-605 | P2 | Generate supported interface features from conversation, documentation, screenshots or recordings. Test, preview and remove them without recompilation. | [#35](https://github.com/OmniMCP-AI/pairfinder/issues/35) |
| PF-606 | P2 | Support reusable menu, toolbar, column, status, preview, view and selection extensions. Explain unsupported requests and offer an exportable feature request. | [#35](https://github.com/OmniMCP-AI/pairfinder/issues/35) |

### 3.7 Tool selection

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-701 | P1 | Discover available tools and suitable alternatives without prior MCP registration. Respect per-purpose and global rules. Request installation permission. Reuse Unix tools where appropriate. | [#23](https://github.com/OmniMCP-AI/pairfinder/issues/23) |
| PF-702 | P1 | Explain the effect before execution. Let users inspect exact arguments, edit and revalidate, or decline. Prefer structured output. | [#23](https://github.com/OmniMCP-AI/pairfinder/issues/23), [#46](https://github.com/OmniMCP-AI/pairfinder/issues/46) |

### 3.8 Native integration

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-801 | P0 | Follow default applications. Show compatible Open With, native Share and Services, Reveal in Finder, and read/write native tags and colors. | [#28](https://github.com/OmniMCP-AI/pairfinder/issues/28), [#42](https://github.com/OmniMCP-AI/pairfinder/issues/42) |
| PF-802 | P0 | Support file clipboard and drag and drop between panes, Finder and compatible apps. Test both directions, modifiers, metadata, collisions and external changes. | [#41](https://github.com/OmniMCP-AI/pairfinder/issues/41) |
| PF-803 | P1 | Add supported system entry points, optional reversible default-handler integration, third-party handoffs, Send To, CLI, deep links and a contextual terminal. | [#36](https://github.com/OmniMCP-AI/pairfinder/issues/36), [#53](https://github.com/OmniMCP-AI/pairfinder/issues/53) |
| PF-804 | P1 | Offer Air, Standard, Pro and Max preferences, familiar interaction presets and conversational customization of menus and warnings. Do not change agent grants. | [#52](https://github.com/OmniMCP-AI/pairfinder/issues/52) |
| PF-805 | P2 | Provide Windows and then Linux shells with native application associations, context menus, transfer conventions and recovery behavior. | [#38](https://github.com/OmniMCP-AI/pairfinder/issues/38), [#59](https://github.com/OmniMCP-AI/pairfinder/issues/59) |

### 3.9 Remote storage

| ID | Priority | Observable outcome | Issue |
| --- | --- | --- | --- |
| PF-901 | P0 | Browse a configured SSH host over SFTP without a mount. Copy one regular file in either direction, with progress, collision avoidance and interruption handling. | [#29](https://github.com/OmniMCP-AI/pairfinder/issues/29) |
| PF-902 | P1 | Support direct SMB/NAS and cloud or corporate shares with multiple accounts. Discover existing connections with permission and transfer on demand. | [#30](https://github.com/OmniMCP-AI/pairfinder/issues/30), [#48](https://github.com/OmniMCP-AI/pairfinder/issues/48) |
| PF-903 | P1 | Add connectors without rebuilding. Expose account and capability limits. Extend to saved destinations, cross-provider transfers, authorized sharing and remote editing in steps. | [#30](https://github.com/OmniMCP-AI/pairfinder/issues/30), [#48](https://github.com/OmniMCP-AI/pairfinder/issues/48), [#49](https://github.com/OmniMCP-AI/pairfinder/issues/49) |

## 4. Non-functional requirements

| ID | Acceptance | Issues |
| --- | --- | --- |
| NFR-1 | No mandatory account or payment for local use. PairFinder’s own source code uses Apache-2.0. Verify the bundled components and required notices before distribution. | [#2](https://github.com/OmniMCP-AI/pairfinder/issues/2) |
| NFR-2 | Cold launch under 1.5 s and first scrollable rows under 1 s for 100,000 local entries. Report environment and completion time separately. | [#3](https://github.com/OmniMCP-AI/pairfinder/issues/3), [#10](https://github.com/OmniMCP-AI/pairfinder/issues/10) |
| NFR-3 | Default to local handling. Explain outbound data, enforce per-folder access, separate MCP grants from model access, and support revocation. | [#4](https://github.com/OmniMCP-AI/pairfinder/issues/4), [#19](https://github.com/OmniMCP-AI/pairfinder/issues/19) |
| NFR-4 | Preserve human control, use private Safe Delete, require recoverability for agent changes and protect system paths. No purge, format, shred or wipe. | [#20](https://github.com/OmniMCP-AI/pairfinder/issues/20), [#40](https://github.com/OmniMCP-AI/pairfinder/issues/40) |
| NFR-5 | Use PairFinder as a single name. Retain the v2 dark twin panels and cyan seam. Avoid Finder imagery and any implied Apple affiliation. | [#25](https://github.com/OmniMCP-AI/pairfinder/issues/25) |
| NFR-6 | Build a portable Rust core with OS integrations in the shell. Test native behavior on macOS first, prioritizing Apple silicon. | [#3](https://github.com/OmniMCP-AI/pairfinder/issues/3), [#6](https://github.com/OmniMCP-AI/pairfinder/issues/6) |
| NFR-7 | Test public behavior on temporary fixtures with teardown, deterministic model responses and actual desktop handoffs. Record release evidence. | [#5](https://github.com/OmniMCP-AI/pairfinder/issues/5), [#6](https://github.com/OmniMCP-AI/pairfinder/issues/6) |

## 5. Changes from v0.1

All original functional IDs remain traceable. PF-103 now uses private Recovery. PF-301 no longer
treats uninspected directories as equal. PF-501 separates initial tools from future disk tools.
PF-503 expands past result lists. PF-601–603 and PF-701–702 separate skills from tools and allow
native operations without a shell. PF-102, PF-105, PF-302 and PF-303 move to P1 so the first
release can deliver an entire reviewed cleanup. PF-407 adds preventive monitoring before the
deeper P1 disk analysis. See the [release fixture](../specs/spec-v0.2-mvp.md#release-fixture).
