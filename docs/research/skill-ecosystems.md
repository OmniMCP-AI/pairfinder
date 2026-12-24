# Skill ecosystems for PairFinder

Surveyed 2026-12-19. This is a source review and a proposed sequence for product review.
No third-party skills were installed or run. The release boundaries below are open.

**Product direction.** Start with a messy folder and ask what it is for. A skill plans the work
and calls tools. A tool performs one operation, often through an existing Unix CLI. Users can
start with a built-in skill, customize it in plain English and share the workflow.

**Recommendation.** Ship one original Spring Cleaning skill first. Study the two organizer
workflows below, adapt document readers where permitted and keep file changes in PairFinder's
review and undo flow. A general marketplace importer can follow the first working cleanup.

## What travels between hosts

The [Agent Skills specification](https://agentskills.io/specification) defines a folder with a
`SKILL.md` containing YAML frontmatter and Markdown instructions. Only `name` and `description` are
required. Keep referenced scripts, documentation and assets alongside the instructions. A skill can
omit its license and compatibility requirements, and the standard marks `allowed-tools` experimental.

For PairFinder, index names and descriptions without running anything. Before enabling a skill,
check its scripts, required executables, file access and network use. Record the upstream URL,
revision and license. Identify any host tools that need a local equivalent.

## Where to look

| Source | What to inspect | PairFinder use |
| --- | --- | --- |
| [Claude Code official marketplace](https://github.com/anthropics/claude-plugins-official) | A [plugin](https://code.claude.com/docs/en/plugins/install) can bundle skills, agents, hooks and MCP servers. | Review the plugin’s `skills/` folder and identify any calls that depend on the rest of the plugin. |
| [OpenClaw and ClawHub](https://docs.openclaw.ai/clawhub) | The registry lists both skills and plugins. [OpenClaw skill metadata](https://docs.openclaw.ai/tools/skills) supports OS filters and `requires.bins` checks. | Search the skill catalog first. Recognize both `darwin` and `macos` and check that every required tool is available to the app. |
| [Hermes Marketplace](https://hermesagent.com/marketplace) | The [Skills Hub](https://hermesagent.com/docs/user-guide/features/skills) can inspect skills before installation and draws from GitHub, ClawHub and skills.sh. Hermes also supports `platforms: [macos]`. | Deduplicate by upstream repository, folder and revision when multiple catalogs point to the same source. |
| [skills.sh](https://skills.sh/docs) | Vercel ranks skills using install telemetry from its [CLI](https://github.com/vercel-labs/skills). | Use the rankings for discovery. Check each candidate’s source for macOS dependencies and redistribution terms. |

## GitHub collections

- [Composio’s awesome-claude-skills](https://github.com/ComposioHQ/awesome-claude-skills) includes
  file and invoice organizers. Compare their proposed grouping and naming rules with a batch rename preview.
- [VoltAgent’s awesome-openclaw-skills](https://github.com/VoltAgent/awesome-openclaw-skills#pdf--documents)
  groups PDF and document tools. Some entries describe uploading files to an API. Flag those separately
  from actions that can run offline.
- [Anthropic’s skills repository](https://github.com/anthropics/skills) offers a separate
  `document-skills` plugin. At revision `c82f95b`, the license files for
  [DOCX](https://github.com/anthropics/skills/blob/c82f95bc9d46711013adb11f692bcd915f559ce0/skills/docx/LICENSE.txt),
  [PDF](https://github.com/anthropics/skills/blob/c82f95bc9d46711013adb11f692bcd915f559ce0/skills/pdf/LICENSE.txt),
  [PPTX](https://github.com/anthropics/skills/blob/c82f95bc9d46711013adb11f692bcd915f559ce0/skills/pptx/LICENSE.txt)
  and [XLSX](https://github.com/anthropics/skills/blob/c82f95bc9d46711013adb11f692bcd915f559ce0/skills/xlsx/LICENSE.txt)
  each specify Apache 2.0. Check third-party dependencies separately before bundling.

## Candidates for the first workflows

| Candidate and evidence | What to use in PairFinder | Reuse decision |
| --- | --- | --- |
| Composio [File Organizer](https://github.com/ComposioHQ/awesome-claude-skills/blob/master/file-organizer/SKILL.md) and [Invoice Organizer](https://github.com/ComposioHQ/awesome-claude-skills/blob/master/invoice-organizer/SKILL.md) | Ask about purpose, suggest groups, then use dates and vendors to propose invoice names. | Study the workflows. Reuse terms for these exact files remain unverified. Write our own instructions. |
| ClawHub [File Organizer](https://clawhub.ai/indigas/skills/claw-file-organizer) | Its listing describes a dry run, filters and undo. Compare its file-type rules against a purpose such as keeping client deliverables separate from drafts. | Use as a test scenario. Verify source, license and actual undo behavior before considering import. |
| Hermes [Microsoft Office](https://github.com/NousResearch/hermes-agent/blob/main/skills/productivity/microsoft-office/SKILL.md) | Read modern Office files with local helpers. Flag unsupported legacy files for review. | MIT declared. Evaluate just the read operations. Replace Hermes-specific calls and test the Python dependencies on macOS. |
| Hermes [Document to Action Items](https://github.com/NousResearch/hermes-agent/blob/main/skills/productivity/document-to-action-items/SKILL.md) | Extract tasks, dates and citations from approved documents. Show uncertain readings in the preview. | MIT declared. Adapt the evidence format for the knowledge skill. Keep external task publishing out of the workflow. |
| [Anthropic document skills](https://github.com/anthropics/skills/tree/c82f95bc9d46711013adb11f692bcd915f559ce0/skills) | Compare their format-specific handling with Hermes on a scanned PDF, a tracked revision and a presentation with notes. | Evaluate one reader per format. Defer document authoring until a workflow needs it. |
| OpenClaw [Summarize](https://github.com/openclaw/openclaw/blob/main/skills/summarize/SKILL.md) | A compact example of a skill declaring a required CLI and model options. | Study the tool declaration. Check where content goes before enabling a model-backed summary. |
| [Obsidian Markdown](https://github.com/obsidianmd/obsidian-skills/blob/main/plugins/obsidian/skills/obsidian-markdown/SKILL.md) from [Obsidian's MIT collection](https://github.com/obsidianmd/obsidian-skills) | Generate useful topic pages with properties and internal links. Evaluate [Graphify](https://github.com/Graphify-Labs/graphify) for relationships between sources. | Adapt Markdown conventions. Test source citations and preservation of manual edits across two wiki updates. |

## Making an existing CLI available to skills

For example, a user asks to group video exports by resolution. PairFinder can offer a tool called
**Read video details** backed by [ffprobe](https://ffmpeg.org/ffprobe.html). The tool accepts a
selected local file and returns dimensions, codec and duration. A skill can use that information
to explain a recommendation. Matching dimensions alone cannot establish that two clips are related.

1. Choose an installed program or a reviewed package. Use its documentation to draft a tool
   definition with inputs, expected output, operating systems, required version and possible effects.
   [CLI-Anything](https://github.com/HKUDS/CLI-Anything) is a reference for generating adapters
   when an application lacks a suitable CLI.
2. Map one operation to a fixed executable and separate arguments. Prefer structured output.
   Check the available macOS version and flags. If the tool is missing, explain which part of
   the plan was skipped. Offer an alternative when possible.
3. Test the draft on disposable samples, including filenames with spaces, unavailable inputs and
   interrupted runs. Show the effects in plain language with exact arguments available in Details.
4. A skill requests tools by capability. PairFinder enforces folder access and network permissions
   separately. For the first release, use read-only helpers in a restricted environment and route
   approved file changes through the Rust file engine. An import cannot authorize itself.
5. Share the skill and tool requirements without personal paths, credentials, folder memory or
   local approvals. Show changes to capabilities when updating a skill.

| Tool candidate | First use | Limit to test |
| --- | --- | --- |
| [ripgrep](https://github.com/BurntSushi/ripgrep/blob/master/GUIDE.md) | Find project names in text files. | Report skipped or unreadable files so partial searches remain visible. |
| [Microsoft MarkItDown](https://github.com/microsoft/markitdown) | Extract text from approved Office and PDF files for classification. | Restrict access to local inputs. Preserve originals and flag missing or low-quality extraction. |
| [Czkawka CLI](https://github.com/qarmin/czkawka) and ffprobe | Find visually similar photos and videos, then explain quality differences. | Keep variants separate from verified identical files. Document revisions need their own comparison. |
| [rclone check](https://rclone.org/commands/rclone_check/) | Verify an archive against the approved source set. | Require content verification and a restore test. An unavailable hash or read error leaves the original in place. |

## Proposed roadmap around one folder

> This folder is for client handoffs. Keep signed contracts, final deliveries and editable masters.
> Group drafts by project. Help me put the rest in cold storage.

| Stage | What the user can do | Evidence it works |
| --- | --- | --- |
| MVP · Spring Cleaning | Choose a folder, state its purpose and see the current tree on the left and a proposed tree on the right. Change a recommendation, approve selected moves or tags, then undo. | A signed PDF and editable source both survive. An ambiguous draft stays in review. Cancel leaves everything untouched. Archive candidates stay in place. |
| Next · Reuse and archive | Save a corrected workflow as a skill, share it, try it on another folder and send approved items to a chosen archive. | The second user chooses their own folders. A disconnected archive leaves originals intact. Restore one item and verify its contents. |
| Advanced · Understand relationships | Group media variants and document revisions, extract knowledge into an Obsidian vault and revisit the folder as new files arrive. | Each suggested relationship has evidence. A wiki claim opens its source. Refresh preserves handwritten notes. |

### Implications for the draft spec

- [PF-503](../requirements/base-requirements.md#35-agent-and-folder-purpose)
  and [issue 21](https://github.com/OmniMCP-AI/pairfinder/issues/21) currently demonstrate search.
  Add a separate organize-and-review scenario with a reversible result.
- [PF-601 through PF-702](../requirements/base-requirements.md#36-skills-and-plugins)
  and [issue 23](https://github.com/OmniMCP-AI/pairfinder/issues/23) combine workflows and shell
  execution. Split reusable skills from the tools they call. The first built-in skill can ship
  before a general importer or a plugin marketplace.
- The [roadmap](../ROADMAP.md) puts disk analysis after the initial MCP server.
  [Issue 19](https://github.com/OmniMCP-AI/pairfinder/issues/19) already promises those tools.
  Expose each capability when its engine is available and tested.
