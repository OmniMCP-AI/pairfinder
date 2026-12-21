# Specialized file comparison

Select one local file in each macOS pane and open **Compare**. Image, PDF, JSON,
CSV, Word and OpenDocument Text comparisons open read-only previews of the
selected files.

| Format | What Compare can show | What to evaluate next |
| --- | --- | --- |
| Image | **Image Overlay** shows dimensions and blends decoded previews on a shared canvas. | Measure the effect of preview downsampling, color profiles and orientation on subtle edits. |
| PDF | **PDF Overlay** renders one chosen page from each unencrypted document and reuses the image overlay. | Evaluate page matching when pages move, and whether extracted text helps explain visual changes. |
| JSON | **JSON Fields** gives each change a path such as `$["items"][0]` and shows the left and right values. | Evaluate separate comparison rules for YAML and other structured formats. |
| CSV | **CSV Cells** shows changed values by one-based logical record and column. It handles doubled quotes, quoted commas and multiline cells. | Evaluate matching records by a user-selected key and aligning columns by header. |
| Word | **Word Body Text Diff** compares the selected DOCX files side by side, including files in different folders. **Document Revisions** also offers this comparison for adjacent candidates. | Evaluate rich comparisons for layout, tables, tracked changes and headers. A rendered preview could reuse the overlay for visual review. |
| OpenDocument Text | **Document Body Text Diff** compares an ODT with another ODT or a DOCX, including files in different folders. | Evaluate table text and rendered comparisons for layout, drawings and embedded content. |
| Spreadsheet | The JSON field display offers a pattern for showing two values and their location. | Evaluate sheet and row matching, formulas versus cached values, and cell formatting. The comparison needs a spreadsheet reader and cell-level semantics. |

Image Overlay identifies the selected file and side when a preview fails. Use
**Reveal in Finder** to locate that original. For unsupported formats, export a
PNG or JPEG copy and compare the copy. If the image exceeds a size limit, use a
copy that fits within 32 MiB and 80 megapixels. PairFinder reads the selected
files without changing them.

JSON comparison ignores whitespace outside values and object key order. Arrays
are compared by index. String escapes are decoded and number tokens retain
their spelling, so `1` and `1.0` appear as a change. A missing field is distinct
from `null`. Added or removed containers show an item or key count at the
container path, and long scalar previews are shortened.

Use UTF-8 `.json` files up to 512 KiB each, with unique keys in each object and
at most 64 levels of nesting. PairFinder reports invalid or unsupported input
on its corresponding side. If the field report would exceed 500 changes or
128 KiB of paths and previews, compare smaller documents or inspect them in an
editor.

CSV comparison accepts UTF-8 files up to 512 KiB, with at most 4,000 records and
4,096 bytes per record. It ignores an initial UTF-8 BOM and line-ending spelling.
Matching uses position, so inserting a record can affect the comparisons below
it. Record 1 includes the header when present. Values remain literal, including
numbers and formulas. A blank cell appears as `""`; an absent cell appears as
**Missing**. Malformed and oversized inputs are reported by side. The same
500-change and 128 KiB report limits apply.

Word comparison uses extracted body text and reports source-specific omissions
or limits. It includes supported table text and omits formatting, tracked-change
history, headers, footers, comments and embedded objects. Select local DOCX
originals. Download cloud placeholders before comparing and open legacy .doc
files in Word.

OpenDocument Text comparison extracts supported paragraphs, headings, lists,
and visible local sections. It omits tables, formatting, tracked changes,
annotations, headers, footers, links to external sections, and embedded
objects. If an extraction is partial, the preview reports which file had
omissions. Select local ODT packages up to 4 MiB, with up to 1 MiB each of
body and styles XML and up to 512 KiB of extracted text. Open the originals
in a document editor if PairFinder skips the comparison or you need to
inspect omitted content.
