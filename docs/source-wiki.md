# Source-linked wiki topics

PairFinder can build an Obsidian-compatible Markdown topic from files you select. Choose an
existing local folder for the vault, separate from your source notes. Build the CLI with
`cargo build --bin pairfinder-wiki` on macOS or Linux.

Preview the topic in the terminal, then give it a new filename when you want to save it.

```sh
target/debug/pairfinder-wiki preview "Pilot migration" "notes/Field notes.md" "notes/Timeline.md"
target/debug/pairfinder-wiki publish "./Research vault" "Pilot migration.md" \
  "Pilot migration" "notes/Field notes.md" "notes/Timeline.md"
```

Open the destination folder as a vault in Obsidian. Each source section links to the
original file and gives line numbers for its headings and sample excerpt. The absolute
local links depend on the files staying at those paths. [Obsidian file links](https://obsidian.md/help/drag-and-drop)

The CLI reads up to 32 explicitly provided UTF-8 `.md` or `.markdown` files. It accepts
regular files up to 512 KiB, 2,000 lines and 8 KiB per line. The topic lists up to eight
hash-prefixed headings and one sample line per source. It marks uncovered material and
skipped sources under **Evidence gaps**. Publication requires at least one usable heading
or excerpt and reads the current source contents.

After a source changes, preview the topic again. Publishing to the same filename reports
a conflict, including after handwritten edits. Publish the updated topic to a new note for
comparison, or merge the changes into the old note by hand.

## Graphify evaluation

We used three synthetic Markdown sources on macOS: a customer handoff, a checklist
with a Markdown link to the handoff, and unrelated photo-editing notes. An assistant
extracted relationships with source line references. Graphify 0.8.14 turned that
extraction into a 14-node graph with 13 extracted and two inferred relationships
and exported 18 Obsidian notes. The explicit checklist link retained its extracted
label. Similar checklist and contract mentions retained their inferred labels.
The photo-editing notes formed their own connected component.
[Graphify 0.8.14 documentation](https://pypi.org/project/graphifyy/0.8.14/)

In two direct exporter refreshes with updated inputs, the exporter replaced the
handwritten additions in a generated note. PairFinder's create-only workflow
keeps the existing note and lets users preview revised evidence or publish a
separate version. Direct Graphify integration and automated conflict comparison
remain open in [issue #33](https://github.com/OmniMCP-AI/pairfinder/issues/33).
