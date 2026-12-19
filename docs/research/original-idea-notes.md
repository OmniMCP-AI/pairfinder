# Original Idea Notes and the xplorer2 Feature Study

Provenance: the product idea originated in voice calls on 2026-12-15 and was captured by automatic
speech transcription, then summarized in Chinese in a private research vault. **This is an English
summary, not a verbatim translation**, and the underlying source is machine transcription rather than
proofread text, so slips and filler survived into the notes. Where the record contains a correction, the
correction is what we act on.

## The idea as stated

An open-source dual-pane file manager for macOS, inspired by "the Rust project that rewrites Windows
Explorer". The initial plan was to take that project as a base, port it to macOS, add dual panes, and add
compare and diff on top of the familiar Windows Explorer shape.

That framing implies the reference project was understood at the time as neither macOS-capable nor
dual-pane. Our survey found projects that already have both, which is why
[the fork decision](ecosystem-survey.md#fork-versus-rewrite) recommends borrowing designs rather than
forking. See also the [candidate identification](ecosystem-survey.md#the-rust-explorer-rewrite), which
remains unconfirmed verbatim.

Follow-up calls added:

- **Quick preview of items for speed** — preview on selection so content can be judged before opening an
  app. This became PF-201 and PF-202.
- **File size and duplicates, with delete suggestions** — see where disk weight lives, find duplicates,
  and let the assistant propose what is safe to delete. This became PF-401 through PF-404.
- **AI-native with a very simple interface** — the AI must not add a second control surface. This became
  PF-504 and the "quiet by default" principle.
- **A Linux-style shell CLI as the execution layer** — route generated operations through a shell rather
  than a bespoke plugin API. This became PF-701 and PF-702.

## The xplorer2 study

The second call asked for deep research into a Windows tool, transcribed as "XYplorer". The owner
corrected the name in writing to **xplorer2** (Zabkat), so xplorer2 is the actual subject; XYplorer
appears only as a transcription artifact and was deliberately not researched to the same depth, to avoid
two competing main lines.

The ask was: its full feature set, its strengths (many features, mature, complete), its weakness (too many
features, hard to learn), and a mapping of that feature set onto what an AI-native, deliberately minimal
macOS dual-pane manager should keep versus cut. The keep-versus-cut table below is our interpretation, not
a specification from the owner.

### Keep (first-class or visible by default)

| Capability | Why keep | Minimal and AI-shaped form |
| --- | --- | --- |
| Dual panes with tabs | Product skeleton, matches "double panel" | Two panes by default; complex layouts hidden behind named scenarios |
| Quick preview | Explicitly requested; xplorer2 proves preview-before-open is a speed win | Preview toggled by a shortcut, not reserved in the default layout |
| Strong search and filtering | Necessary in large directories; well suited to an AI issuing the query | One search field; natural language becomes a filter |
| Folder sizes and large-file insight | Matches the "look at size" request | Usage bars and ranked lists; AI explains why something is large |
| Duplicate finding | Matches "duplicates plus delete suggestions" | Algorithmic detection plus AI advice, deleting only after confirmation |
| Pane compare with difference marking | Matches compare; close to the "compare" half of Synchronize Panes | Differences highlighted across panes; a real sync wizard is separate |
| Basic file operations | Copy, move, delete, rename | Standard shortcuts; less is more |
| Undo and a confirmation gate | Consistent with the Folia and Tandem safety narrative and with suggestion-only deletion | AI only proposes |

### Cut or demote behind progressive disclosure

| Capability | Why cut or defer | Note |
| --- | --- | --- |
| The scrap-container concept | Its own documentation calls it strange to get used to; conflicts with a very simple interface | Smart collections or saved search results substitute; the scrap vocabulary does not arrive |
| Macros, scriptable columns, heavy DOS-style automation | High learning and maintenance cost | An AI agent plus a confirmation gate replaces the scripting entry point |
| Large appearance option forests: colour-rule trees, skins, per-command shortcut sprawl | The main UI debt behind "too many features" | Ship two or three themes; advanced settings live one level down |
| Miller columns as a co-default with dual panes | Two navigation models stacked on each other | macOS Column view may return as an option; dual panes remain the default |
| Shred, split and join, deep hard-link tooling | Niche and risky | An expert menu, or omit |
| The full WCX, WDX and WLX plugin universe | Specific to the Windows shell; macOS needs a different model | No 1:1 port |
| An action named synchronize that only marks | Misleading, and a real double-work trap | If sync exists, the wizard says so in one step; compare and sync stay two verbs |
| Ribbon plus classic menus as two primary navigations | Two cognitive surfaces | Pick one minimal primary navigation |

### What the study implies for an AI-native design

xplorer2 demonstrates that preview, dual panes, search, and size and duplicate insight are the efficiency
core. Its difficulty comes from the number of concepts and the depth of automation and customization, not
from preview itself. A minimal AI-native version should therefore: show only the keep list by default;
trigger search, dedupe, size explanation and delete advice through natural language; route every
destructive action through a confirmation sheet; and keep scrap containers, macros and plugin forests off
the first screen.

## Uncertainties in this record

1. XYplorer in the transcription and the corrected xplorer2 are different products. Only xplorer2 was
   studied in depth.
2. "Too hard to learn" as a third-party quote was not matched verbatim in non-vendor reviews; the
   weakness case rests on the vendor's own learning-curve language, the scrap concept, and manual size.
3. Lite, Professional and Ultimate feature boundaries follow the vendor comparison table and were not
   verified by installing each edition.
4. The cited CNET review covers an old version (4.3.0.0, 2019) and serves only as historical third-party
   sentiment.

## Sources

1. Voice call `call-59f984df-492b-4c68-8c0d-d2f5aa83ca82` (2026-12-15), automatic transcription
2. Voice call `call-ecce47e4-99ce-417c-af2e-072f3f7dbda5` (2026-12-15), agent relay in English
3. Owner's written correction in chat, preserving the original typo, establishing xplorer2 as the subject
4. https://www.zabkat.com/
