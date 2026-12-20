# Specialized file comparison

Select one local file in each macOS pane and open **Compare**. Image, PDF and
JSON comparisons open read-only previews of the selected files.

| Format | What Compare can show | What to evaluate next |
| --- | --- | --- |
| Image | **Image Overlay** shows dimensions and blends decoded previews on a shared canvas. | Measure the effect of preview downsampling, color profiles and orientation on subtle edits. |
| PDF | **PDF Overlay** renders one chosen page from each unencrypted document and reuses the image overlay. | Evaluate page matching when pages move, and whether extracted text helps explain visual changes. |
| JSON | **JSON Fields** gives each change a path such as `$["items"][0]` and shows the left and right values. | Evaluate separate parsers and comparison rules for YAML, CSV and other structured formats. |
| Word | **Document Revisions** compares extracted body text for two adjacent DOCX candidates and reports omissions. | Evaluate rich comparisons for layout, tables, tracked changes and headers. A rendered preview could reuse the overlay for visual review. |
| Spreadsheet | The JSON field display offers a pattern for showing two values and their location. | Evaluate sheet and row matching, formulas versus cached values, and cell formatting. The comparison needs a spreadsheet reader and cell-level semantics. |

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
