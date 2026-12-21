# Source-linked wiki topics

PairFinder can build an Obsidian-compatible Markdown topic from files you select. Choose an
existing local folder for the vault, separate from your source notes.

On macOS, open **File → Wiki Topic…**. Enter a topic title, select the source files and
vault, and give the new note a `.md` filename. Select **Preview** to review the sampled
evidence, then **Publish Note** to create the file. If the evidence changes before saving,
PairFinder asks for a new preview.

To revisit a topic, select **Refresh Topic**, pick a starting note in the vault root, and
choose a fresh revision filename. **Preview** shows source changes and the diff.
**Save Revision** creates a separate copy and carries forward handwritten material outside
the generated section. If a readable source changes after you preview, review it again before
saving, even if the sampled lines are the same. Edits inside the generated section
require a manual merge.

To preview the same set of sources again, select **Saved Sources**, choose the vault and
starting note, and click **Review Saved Paths**. Check the recorded paths and fingerprint
before choosing **Preview Saved Sources**. Repeat the preview as the source contents change.
PairFinder reports missing files, symbolic links and handwritten conflicts. If the note’s
recorded paths change, PairFinder refuses the preview until you explicitly review the paths
again. The review lasts while the window is open and the selection stays the same. Use
**Refresh Topic** with explicitly selected files to save a separate revision.

After reviewing paths, choose **Schedule Hourly Check** to check one topic now
and hourly while PairFinder is open. Open **Scheduled Reviews → Manage
Schedule… → Wiki Topic** to see the latest read-only report, pause or revoke the
schedule. **Stop All Scheduled Reviews** also stops wiki checks. The schedule
expires when PairFinder quits. PairFinder requires a fresh review if the vault
directory is replaced or the recorded source paths change. Use **Refresh
Topic** to review and save any revision yourself.

## Use the CLI

Build it with `cargo build --bin pairfinder-wiki` on macOS or Linux. Preview the topic
in the terminal, then give it a new filename when you want to save it.

```sh
target/debug/pairfinder-wiki preview "Pilot migration" "notes/Field notes.md" "notes/Timeline.md"
target/debug/pairfinder-wiki publish "./Research vault" "Pilot migration.md" \
  "Pilot migration" "notes/Field notes.md" "notes/Timeline.md"
```

Open the destination folder as a vault in Obsidian. Each source section links to the
original file and gives line numbers for its headings and sample excerpt. The absolute
local links depend on the files staying at those paths. [Obsidian file links](https://obsidian.md/help/drag-and-drop)

PairFinder reads up to 32 explicitly selected UTF-8 `.md`, `.markdown`, or `.txt` files. It accepts
regular files up to 512 KiB, 2,000 lines and 8 KiB per line. The topic lists up to eight
hash-prefixed headings per Markdown source and quotes a sample line where available. It marks uncovered material and
skipped sources under **Evidence gaps**. Publication requires at least one usable heading
or excerpt and reads the current source contents.

**Observed relationships** records relative Markdown links between readable selected files.
Each entry shows the direction of the link, the line where it first appears, and links to
both originals. PairFinder matches destinations against the selection. A link in a source
does not add its destination to the selection. Topics show up to 32 observed relationships.

## Refresh a published topic

Pass the published note and the files you want to use for the next revision. The
refresh prints which sources changed, which fell out of the selection, and which
became unavailable. It also shows a diff of the generated Markdown.

```sh
target/debug/pairfinder-wiki refresh "./Research vault" "Pilot migration.md" \
  "Pilot migration" "notes/Field notes.md" "notes/Timeline.md"
```

To save a revision, add `--save-as` with a new filename. Use that file as the
starting note for the next refresh.

```sh
target/debug/pairfinder-wiki refresh "./Research vault" "Pilot migration.md" \
  --save-as "Pilot migration revised.md" \
  "Pilot migration" "notes/Field notes.md" "notes/Timeline.md"
```

Write personal notes after the `<!-- /pairfinder-wiki -->` comment or put
frontmatter before the `<!-- pairfinder-wiki:v1` comment in the Markdown source.
The revision carries both areas over as written. It leaves the original page and
sources intact. Edits inside the generated section are flagged in the preview and
require a manual merge. Saving also requires at least one source with usable evidence.

For pages published before revision tracking was available, refresh shows a diff
for manual review. To start tracking from those pages, publish a new note and
copy over the handwritten material.

### Repeat a read-only preview

For a published note with revision tracking, list its recorded source paths.
This command reads the note itself. Review the paths and copy the value shown
after `Source scope:` into the next command.

```sh
target/debug/pairfinder-wiki refresh-scope "./Research vault" "Pilot migration.md"
target/debug/pairfinder-wiki refresh-saved "./Research vault" "Pilot migration.md" \
  "<source scope fingerprint>" "Pilot migration"
```

You can repeat `refresh-saved` with the same fingerprint as evidence changes.
It prints the source changes, generated diff and any handwritten conflicts.
It skips sources that are missing or now reached through a symbolic link.
If the recorded paths change, review the new list before approving it.
Keep the reviewed fingerprint outside the vault. To save a revision, use
`refresh --save-as` with the sources you want to use.

## Graphify evaluation

On macOS, we tested a synthetic customer handoff, a checklist with a Markdown
link to the handoff, and unrelated photo-editing notes. An assistant
extracted relationships with source line references. Graphify 0.8.14 turned that
extraction into a 14-node graph with 13 extracted and two inferred relationships
and exported 18 Obsidian notes. The explicit checklist link retained its extracted
label. Similar checklist and contract mentions retained their inferred labels.
The photo-editing notes formed their own connected component.
[Graphify 0.8.14 documentation](https://pypi.org/project/graphifyy/0.8.14/)

In two direct exporter refreshes with updated inputs, the exporter replaced the
handwritten additions in a generated note. PairFinder previews conflicts and
saves revisions to a new filename. The published topic uses evidence from the
selected files. Direct Graphify integration remains a separate step.
