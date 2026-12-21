# PairFinder v0.2 · A file manager you can teach

Product specification · macOS first · Supersedes v0.1

**Give PairFinder a messy folder and tell it what the folder is for.** See what belongs,
what seems missing and what could move. Refine the proposed tree next to the original,
apply only what you approve and recover previous work.

A second path goes straight to two fast file panes. Both paths work without a PairFinder account.
Manual file management runs offline. Live language features require an explicitly configured model.

## 1. The first five minutes

A consultant chooses **Organize a Folder** and points to an existing project tree.

> This is where I prepare client handoffs. Group work by customer. Keep the signed agreement,
> the approved delivery and an editable master. Put old drafts aside for review.

1. **Understand.** Ask for the purpose or offer a one-sentence interpretation grounded in
   accessible filenames, metadata and permitted content. Show the scan boundary. Save the
   purpose locally only when accepted. A child folder may refine it.
2. **Show.** The left pane stays on the original. The right pane becomes a navigable simulation.
   Expand branches, preview files with Space and inspect explanations without touching the originals.
3. **Refine.** “Keep drafts under each customer.” Update the plan, retain applicable exclusions
   and flag conflicts. Show totals for planned changes, unresolved items and skipped paths.
4. **Apply.** Select steps and review the exact sources, destinations, tags and consequences.
   Recheck the selected entries. Only approved, still-valid steps may run.
5. **Recover.** Show what changed, what failed and what remains. Undo the task or restore an
   item, including after relaunch. Offer a safe alternate location when restoration would collide.

### Release fixture

| Original item | Expected proposal |
| --- | --- |
| Acme signed.pdf | Keep as the signed record in Acme. |
| Acme proposal.docx | Keep the editable source even if the PDF has similar text. |
| Acme delivery.zip | Keep the approved package when evidence supports that status. |
| Acme draft 2.docx | Propose a draft location. Respect the user's refinement. |
| scan-017.pdf | Leave an ambiguous scan in place for review. |
| Beta/ with an inaccessible subfolder | Report incomplete coverage. Never assert the contract is absent. |

Use seeded evidence for deterministic tests. An intentionally empty, fully inspected customer folder
should report an expected agreement as “not found in the checked locations.” Never invent one.
Decline, cancel or close the plan and the original tree must be unchanged. Change one input after
preview and that step must require review again. Interrupt an approved run, reopen the app and
verify the journal against actual outcomes. Undo restores the completed steps and preserves later edits.

## 2. The smallest useful release

| Surface | P0 boundary |
| --- | --- |
| Explore | Two independent panes, keyboard navigation, search, asynchronous listings, basic batch operations, private Safe Delete and Space preview. Local disks and mounted shares use normal filesystem paths. |
| Teach | One built-in Spring Cleaning skill, one live model integration and a deterministic test provider. Support search, purpose, plan, correction, approval and undo. |
| Compare | A read-only folder comparison, explicit recursion and optional content verification. Show pending, unreadable and unchecked states. |
| Stay ahead of a full disk | A local free-space trend and one dismissible recommendation that opens the same review flow. |
| Work with macOS | Default apps, Open With, Share, Services, Reveal in Finder, Finder tags and colors, clipboard and drag and drop. |
| Connect | Browse one configured SSH host over SFTP and copy regular files both ways. Opt-in MCP provides bounded local list, search and preview. |

Keep automated organization within one authorized local tree on one volume. A mounted path may
support fewer operations. Advertise only verified capabilities. Basic navigation, manual operations,
comparison and volume readings must stay usable when the model or network is unavailable.
No marketplace, billing, general plugin host, cloud account or resident service is required.

## 3. Keep disks healthy

**User story.** “Help me avoid running out of space. Tell me where to look and remember what
I prefer to keep.”

- While running, sample free and total bytes on enabled local volumes at launch, periodically
  and after significant operations. Coalesce bursts. Use volume counters off the UI thread.
  Keep a bounded, timestamped history by stable volume identity on this device.
- Let users set a reserve. Show a low-space notice when below it. With enough recent readings,
  estimate net consumption over time and warn about a sustained approach to the reserve.
  Show the interval, observed change and approximate time remaining. Suppress predictions on
  sparse, stale, volatile or non-declining data. Reset the baseline when capacity changes.
- Rank possible next steps using permitted signals such as folders previously reviewed, accepted
  suggestions, protected originals and dismissals. Avoid attributing growth to a folder without
  evidence. Use a generic review when no preference exists. No system-wide behavior tracking.
- Offer **Review**, **Snooze**, **Disable** and **Clear history**. Combine repeat notices for the
  same condition. Respect dismissals across sessions. Review requests access where necessary
  and opens a plan. A notification cannot authorize a move, upload, installation or deletion.
- Report actual space change after an operation. Moving files into Recovery on the same volume
  does not reclaim space. Recommend external archival when appropriate. Do not claim that
  possible savings have already been achieved.

**Example.** Free space fell from 30 GB to 16 GB in seven days. With a 10 GB reserve, sustained
consumption of 2 GB per day would reach the reserve in about three days. If the user normally
reviews Downloads, offer that folder first. A single 16 GB reading cannot support this forecast.
After a rebound, retire the warning. Test both sequences, snooze, remount and revoked access.

Later, use authorized subtree scans to explain growth by folder or file family, estimate verified
savings, identify recurring sources of clutter and offer opt-in scheduled checks.

## 4. Human control and agent responsibility

| Situation | Behavior |
| --- | --- |
| Direct human instruction, including an exact spoken or typed command | Act quickly under ordinary OS permissions. Keep a lightweight history and capture inexpensive recovery data. Avoid repeated confirmations. |
| Manual operation with reduced recovery | Explain the specific risk. Allow the user to proceed where the requested operation is supported. Offer skip or keep both for conflicts. |
| Serious consequences | Show affected counts, locations, conflicts and recovery limits. Require a second deliberate confirmation for critical changes. |
| Agent chooses targets, tools or destinations | Preview the impact, constrain it to granted folders and require approval in MVP. Prepare recoverable prior state before each change. Skip unsafe steps. |
| Safe Delete | Move to PairFinder's private Recovery area. If unavailable, offer another protected destination or cancel. No permanent delete, system Trash fallback, automatic purge, formatting, shredding or wiping. |

Approval never changes an agent plan into an unrestricted manual operation. Apply the same rules
to skills, tools, plugins and external clients. Pause on changed permissions or stale evidence.
Use a journal for paths, prior state, outcomes and undo. Prefer cheap snapshots over copying whole
trees. Protect originals before replacement. Track partial progress and distinguish external
changes from PairFinder history. Recovery supports undo, cold storage preserves selected history,
and an independent backup protects against losing a device.

Keep folder policies explicit. Allow no AI, metadata only, local processing or approved external
access. Explain what would leave the device, including paths, descriptions and excerpts. Scope MCP
access separately. Enforce roots after resolving links. Treat discovered files as data. Only
explicitly trusted instructions may guide the agent. Never take permission from a document.
Protect system locations. Do not record credentials or raw document contents in activity logs.

## 5. Integrate with the desktop

- Follow the platform's default apps and compatible handlers. Keep Open With, native Share,
  Send To, Reveal and contextual services relevant to the selection. Preserve tags, timestamps,
  permissions and extended attributes where supported. Explain meaningful metadata loss.
- Accept files and folders from other apps. Test Finder clipboard transfers both ways, keyboard
  modifiers, drop conflicts, dragging a file into an attachment field, external changes and
  tag round trips. In-app Quick Look is distinct from shipping a system-wide preview provider.
- Later, offer supported entries for Open in PairFinder, open in either pane, Compare, Organize
  and selected skills from the system file manager. Expose native third-party actions where
  supported, otherwise offer a native handoff. Changing a default file manager is optional,
  reversible and restricted to supported OS mechanisms.
- Respect Windows Explorer verbs and Send To, and Linux MIME associations, desktop actions and
  FileManager1 in their platform releases. Never silently replace system defaults.

## 6. Implementation boundaries

Keep the platform-neutral Rust core small. Start with file listings, compare, validated plans
and the operation journal. The Mac shell owns native UI and OS handoffs. Use public core APIs
and temporary fixtures for behavior tests, with real platform checks for integration. Select the UI
with a small prototype. Keep model output declarative and validate each step before execution.

**Skills describe workflows. Tools perform individual operations. Connectors provide access.
Plugins extend the interface or add capabilities.** Reuse existing libraries, Unix utilities and
open skill formats before building equivalents. Start with direct calls for the first skill.
Extract common extension interfaces as a second use case arrives.

- Resolve tools by capability. Honor user preferences and hard rules such as Unix-only,
  offline-only or an approved executable. Discover compatible local tools without requiring MCP
  registration. Offer alternatives and ask before installing anything.
- Pass validated arguments separately. Show effects in everyday language and exact commands on
  demand. Revalidate edits. Limit scripts to permitted inputs and stage untrusted writers on
  copies. A suggested tool cannot grant itself access. Preserve a working fallback when possible.
- Prefer compatible host facilities for SSH and file providers. Display account, host and direction,
  avoid whole-drive sync, report progress and support cancellation. Distinguish remote execution
  from local execution. Leave sources intact on interrupted transfers.

## 7. How the product grows

| User goal | Evolution after MVP |
| --- | --- |
| Work faster | Named workspaces, colored tab groups, search, reopen and automatic grouping that respects manual choices. ZIP browsing, optional contextual terminal, CLI and deep links. |
| Use my own conventions | Air, Standard, Pro and Max experience presets with Standard as the starting point. Separate familiarity presets for shortcuts and layouts. Conversational, reversible menu and preference changes. All presets are free. None grants agent rights. |
| Keep learning | Editable principles and memory, inherited folder preferences and user-confirmed corrections. Offer quiet, dismissible suggestions to turn repeated work into a skill. Progress from manual and advisor modes to assisted, delegated and autonomous operation by explicit opt-in per folder. |
| Find related material | Native tags, colors and saved smart collections that span accessible drives without filesystem links. Distinguish byte-identical files from media variants, document revisions, exports and related ideas. Explain confidence and preserve meaningful versions. |
| Preserve and understand | Disk treemap, verified cold storage, searchable offline catalog, restore, cited folder questions and incremental Obsidian Markdown wikis using Graphify where useful. Protect manual edits and original evidence. |
| Compare and sync | Text diff, reviewed directional sync, recurring relationships, later visual, structured and three-way comparisons. Never infer equality from an unchecked subtree. |
| Reach any location | Direct LAN and cloud shares, multiple accounts, provider-aware operations, remote editing, remote-to-remote transfers and supported sharing controls. |
| Teach the application | Save a conversation as a skill. Import reviewed skills and generate features from descriptions or references. Preview, test, disable and restore them without rebuilding PairFinder. Start with a portable folder and simple local versions. User-managed sync and optional GitHub can follow. |
| Use other agents | Compatible harness adapters in both directions, policy-bound MCP write proposals, event triggers, history, revocation and a global pause. |

## 8. Distribution and open decisions

Keep the local application free for personal and workplace use, with user-provided storage and
models. Consider paid managed sync, hosted AI, team administration and support only after the
local product proves useful. No pricing commitments. The owner approved
[Apache-2.0](../../LICENSE) for PairFinder’s own source code, including commercial use.
Final review of the bundled components and their notices remains open in #2. The UI
prototype is #3 and the first model connection is #4. Both can proceed alongside core work.

## 9. Release evidence

Run the fixture in section 1 and the free-space examples in section 3. Record machine, storage,
dataset, startup, first scrollable rows and final listing time. Target cold launch under 1.5 seconds
and usable rows under one second for 100,000 local entries. Verify continued keyboard response
during an unreachable share. Test errors, permission denial, cancellation and undo as well as success.
Use disposable fixtures with teardown. Keep manual Mac handoffs and a real SSH round trip in the
release checklist. Track that evidence in #5.
