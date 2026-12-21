# Naming, Trademark Screening and Brand

Screening date: 2026-12-18. **This is a research memo, not legal advice.** A trademark attorney should
run Class 9 and Class 42 clearance searches before the name is final.

## Decision

**The name is PairFinder.**

## Candidate screening

Checked against crates.io, the npm registry, domain registration and public trademark databases on
2026-12-18.

| Name | crates.io | npm | Domain | Trademark risk | Verdict |
| --- | --- | --- | --- | --- | --- |
| **PairFinder** | Clear | Clear | See the exact-name registry check below | None found | **Selected** |
| TwinDeck | Clear | Clear | `.com` taken since 2010; `.app` free | Stemid (Netherlands, composite building materials) TwinDeck and Water Lane TWINDECK (aluminium decking), neither software | Runner-up; would need `twindeck.app` or `.dev` |
| PariFinder | Clear | Clear | `.com` free | None found | Rejected: easily misspelled |
| Scout | Taken | Taken | `.com` taken since 1985 | Multiple Class 9 and 42 registrations and applications, including AI software | Rejected |
| Brace | Taken (abandoned) | Taken (editor component) | `.com` taken since 1997 | Brace Software Inc. holds a registered SaaS trademark | Rejected |
| Trove | Taken | Taken (a file tool) | `.com` and `.app` taken | OpenStack TROVE; Retriever Labs filed a May 2026 application for AI-driven content organization and retrieval software, closely overlapping our description | Rejected |

## Apple trademark risk

**Assessment: Apple very likely has no objection to PairFinder, provided three red lines are held.**

The situation:

- Apple holds a registered **FINDER** trademark (USPTO Reg. 3759798, Class 9, software for organizing,
  managing, viewing and browsing files; filed 2008, renewed). PairFinder's product description falls in
  a similar class.
- Apple has **not** registered PAIRFINDER or PAIR FINDER.
- Precedent: `*Finder` names coexist on macOS without Apple removing them — Path Finder (Cocoatech, over
  20 years), XtraFinder, Default Folder X. In the macOS ecosystem `*Finder` behaves close to a generic
  root.
- "Pair" (two panes, side by side) is a distinctive leading element, so the overall meaning and visual
  association differ from Finder.
- Existing same-name users are all in unrelated fields: PairFinder (Simplified Media, an Iowa telecom
  fibre field tool) and Pair Finder (TinyNinza, a children's matching memory game). Different classes, so
  low conflict probability — but the word is not untouched territory.

### Three red lines

Holding these keeps exposure minimal:

1. **The icon must not imitate Finder.** No smiley, no smiley-derived "F", no Apple-blue gradient or
   other trade-dress resemblance. Trade dress is a higher practical risk than the word mark, so this is
   the most important line.
2. **Copy must not trade on Apple's brand.** No "Finder for ..." tagline; no implication of being an
   Apple product or a macOS component (App Store Review Guideline 4.1 also forbids this); the website must
   not make "for Mac" the dominant visual.
3. **Never use "FINDER" as a standalone element.** Do not enlarge it on its own or emphasize it as a
   tagline.

Residual uncertainty: Apple's FINDER is a standard-character mark, so in principle it could claim
confusion against combinations containing FINDER. Apple's observed behaviour targets only products that
trade on officialdom. Before finalizing, have counsel check prior-use records for the children's game
Pair Finder inside Class 9.

## Logo direction

**Selected: version 2 — a dark tile with two symmetric rounded rectangles separated by a cyan light
seam** (decided 2026-12-19; to be refined later).

Design intent, consistent with the red lines above:

- Two symmetric parallel rounded rectangles are the dual-pane pair; the glowing cyan seam between them is
  the AI proposal channel.
- No smiley, no magnifier, no Apple-blue gradient, no wordmark. Linear and Raycast-style developer-tool
  aesthetic.
- Legible at 32px; light and dark variants are inversions of the same geometry.

Candidates in `assets/brand/`:

| File | Description | Status |
| --- | --- | --- |
| `pairfinder-logo-v2-dark.png` | Dark tile, two frames, cyan light seam | **Selected direction** |
| `pairfinder-logo-v1-door-violet.png` | Opening double panels with a gold seam | Alternative — suits a website hero, not the Dock |
| `pairfinder-logo-v3-teal-pillars.png` | Teal tile, two pillars with gold dots | Alternative — product-like but the dual-pane read is weak |

The v2 draft exports share the geometry of the selected concept. The outlines
are wider so the two panes and the seam remain distinct in renders at 32 and
128 pixels on dark and light backgrounds. The seam is bright cyan on charcoal
and deeper teal on the light tile. Both 1024-pixel PNGs have transparent
corners.

| Appearance | Vector master | 1024-pixel export |
| --- | --- | --- |
| Dark | [SVG](../../assets/brand/pairfinder-icon-v2-dark.svg) | [PNG](../../assets/brand/pairfinder-icon-v2-dark-1024.png) |
| Light | [SVG](../../assets/brand/pairfinder-icon-v2-light.svg) | [PNG](../../assets/brand/pairfinder-icon-v2-light-1024.png) |

The drafts use two outlined panes and a separator with no face, standalone
wordmark, or magnifier. Owner review of the exports and formal search for
similar names and logos are pending before public launch.

A raster check on 2026-12-21 rendered both drafts at 32 and 128 pixels on light
and dark backgrounds. The pane outlines and cyan seam remained readable in the
dark draft at 32 pixels. The light draft's tile edge was less distinct on the
light background. The dark PNG also round-tripped through macOS `iconutil` with
alpha at 32, 128, and 1024 pixels.

Icon guidance for future iterations, given the dual-pane and AI positioning:

- Core image: two panels or doors opening, corresponding directly to the dual pane; the left may read
  darker than the right for depth.
- Avoid: any circular face motif, Apple-blue gradients, and a magnifier, which collides with both Finder
  and the Scout-style association family.
- AI accent: a thin seam of light or cursor between the panes, suggesting proposals arriving from the
  middle. No robot head.
- Form: macOS rounded-rectangle tile with a simple geometric glyph; a dark and a light variant; verify at
  32px and 128px.

## Exact-name registry check

Checked on 2026-12-21 using the selected spelling.

| Name | Registry result |
| --- | --- |
| `pairfinder.com` | Registered. The registry records a creation date of 2004-09-24. [Verisign RDAP](https://rdap.verisign.com/com/v1/domain/pairfinder.com) |
| `pairfinder.app` | No registration record returned. [Google Registry RDAP](https://pubapi.registry.google/rdap/domain/pairfinder.app) |
| `pairfinder.dev` | No registration record returned. [Google Registry RDAP](https://pubapi.registry.google/rdap/domain/pairfinder.dev) |
| `pairfinder`, `pairfinder-core` | No crate entries returned. [PairFinder crate index](https://index.crates.io/pa/ir/pairfinder), [PairFinder Core crate index](https://index.crates.io/pa/ir/pairfinder-core) |
| `pairfinder` on npm | No package entry returned. [npm registry](https://registry.npmjs.org/pairfinder) |

Registrar availability and pricing require a separate check. Formal name and logo clearance
remain open in [#25](https://github.com/OmniMCP-AI/pairfinder/issues/25).

## Sources

1. crates.io API (2026-12-18)
2. npm registry (2026-12-18)
3. Verisign RDAP and whois (2026-12-18)
4. USPTO TESS and Justia Trademarks public searches (web search, informal freedom-to-operate)
5. USPTO Reg. 3759798 (FINDER, Apple Inc.), public record
6. cocoatech.io (evidence that Path Finder continues to operate)
7. Apple App Store Review Guidelines 4.1, public page
8. GitHub repository search for "pairfinder" (2026-12-18; all prior same-name projects are outside our class)
