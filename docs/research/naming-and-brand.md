# Naming, Trademark Screening and Brand

Initial screening on 2026-12-18. Sources for PairFinder were rechecked on 2026-12-21.

## Decision

**PairFinder is the working name.** Release acceptance in
[#25](https://github.com/OmniMCP-AI/pairfinder/issues/25) remains open pending formal clearance of
the name and final logo. Apple's position on the name is unknown.

## Candidate screening

Checked against crates.io, the npm registry, domain registration and public trademark databases on
2026-12-18.

| Name | crates.io | npm | Domain | Trademark screening | Verdict |
| --- | --- | --- | --- | --- | --- |
| **PairFinder** | No entry | No entry | See the exact-name registry check below | Apple's FINDER registration and third-party uses below | **Working name** |
| TwinDeck | Clear | Clear | `.com` taken since 2010; `.app` free | Stemid (Netherlands, composite building materials) TwinDeck and Water Lane TWINDECK (aluminium decking), neither software | Runner-up; would need `twindeck.app` or `.dev` |
| PariFinder | Clear | Clear | `.com` free | None found | Rejected: easily misspelled |
| Scout | Taken | Taken | `.com` taken since 1985 | Multiple Class 9 and 42 registrations and applications, including AI software | Rejected |
| Brace | Taken (abandoned) | Taken (editor component) | `.com` taken since 1997 | Brace Software Inc. holds a registered SaaS trademark | Rejected |
| Trove | Taken | Taken (a file tool) | `.com` and `.app` taken | OpenStack TROVE; Retriever Labs filed a May 2026 application for AI-driven content organization and retrieval software, closely overlapping our description | Rejected |

## Trademark and App Review screening

- On 2026-12-21, the public USPTO Trademark Search in field-tag mode displayed `No results found`
  for `FM:/pairfinder/ OR FM:/pair finder/ OR FM:/pair[-]finder/`, with all statuses and classes
  unfiltered. The positive control `FM:/finder/ AND SN:77523707` displayed `Result 1 of 1` for
  Apple's **FINDER**, registration 3759798, with status `REGISTERED`.
  [USPTO Full Mark search help](https://tmsearch.uspto.gov/?page=help),
  [USPTO positive-control record](https://tmsearch.uspto.gov/search/search-results/77523707)
- On the same date, the WIPO Global Brand Database returned no results using **Match exact expression**
  for `PairFinder`, `Pair Finder` and `Pair-Finder`, with no office, designation or class filters.
  The control `FINDER` returned records through the same interface.
  [WIPO Global Brand Database](https://branddb.wipo.int/en/similarname) ·
  [Database coverage](https://branddb.wipo.int/en/coverage)
- Apple lists **Finder®** as operating system software. The USPTO records Apple's **FINDER** as an
  active standard-character U.S. registration (serial 77523707, registration 3759798, renewed in 2019).
  Its Class 9 goods include file organization, management and browsing software, which overlaps with
  the intended use of PairFinder. [Apple Trademark List](https://www.apple.com/legal/intellectual-property/trademark/appletmlist.html),
  [USPTO TSDR case record](https://tsdr.uspto.gov/statusview/sn77523707)
- Apple's third-party guidelines restrict use of Apple trademarks as part of a product name, subject to
  the stated exceptions. The compatibility provision covers factual references under conditions that
  include keeping the Apple mark outside the product name and less prominent than the product brand.
  The guidelines also restrict use of Apple icons, imitation of its trade dress and suggestions of
  Apple endorsement. [Apple trademark usage guidelines](https://www.apple.com/legal/intellectual-property/guidelinesfor3rdparties.html)
- For an App Store submission, Guideline 4.1 addresses copycats and impersonation and requires approval
  to use another developer's brand, product name or icon in an app's name or icon. Store review is a
  separate decision from trademark clearance. [App Review Guideline 4.1](https://developer.apple.com/help/app-review/guideline-reference/4-1-prevent-copycat-rejection/)
- Cocoatech markets **Path Finder** as a dual-pane Mac file manager. Its public product page establishes
  a similar name in the same market. Any permission or review history for that name is unknown.
  [Cocoatech Path Finder](https://cocoatech.io/)
- Simplified Media LLC markets **PairFinder** as a web and Android reference for copper telephone cable
  color codes and DSL diagnostics. TinyNinza offers **Pair Finder** as a browser-based picture-matching
  game for children. Registration status, classes and priority for these uses remain unverified.
  [Simplified Media](https://simplifiedmedia.net/index.html),
  [TinyNinza Pair Finder](https://tinyninza.com/games/pairfinder/)

The exact-name U.S. and WIPO searches are part of screening. Before public release, have trademark
counsel assess the name and final icon in the intended markets, including the similar names and
third-party uses above.
The search should cover similar registered and pending marks, unregistered uses and related goods and
services, including software in Class 9 and relevant Class 42 services.
[USPTO comprehensive clearance guidance](https://www.uspto.gov/trademarks/search/comprehensive-clearance-search-similar-trademarks)

### Similar U.S. software names

On 2026-12-21, USPTO returned no marks for
`FM:/(pair|pare|pear)[ -]*find(e|a)?r(s)?/` across all statuses and classes.
A separate search for live marks containing `FINDER` returned 16 records when
limited to classes 009 or 042 and goods or services with terms for files and
management, browsing or organization.
[USPTO field-tag search reference](https://tmsearch.uspto.gov/?page=help)

```text
FM:/.*finder.*/ AND LD:true AND IC:(009 OR 042) AND GS:(file* AND (manag* OR brows* OR organiz*))
```

| Record | Status and related goods or services |
| --- | --- |
| Apple FINDER | Active U.S. registration for software that includes organizing, managing and browsing files. [USPTO 77523707](https://tmsearch.uspto.gov/search/search-results/77523707) |
| WebMinds EASYDUPLICATEFINDER | Active U.S. registration for software for managing computer files. Include it in the review of PairFinder's duplicate-file workflow and copy. [USPTO 86137694](https://tmsearch.uspto.gov/search/search-results/86137694) |
| QNAP QFINDER | Pending U.S. application covering computer utilities and network administration. Include it in the review of PairFinder's network-share workflow and copy. [USPTO 50208030](https://tmsearch.uspto.gov/search/search-results/50208030) |

The searches cover selected U.S. federal wordmark fields. The formal review
still needs to consider the complete names, artwork, relevant unregistered
uses and intended markets. [USPTO clearance guidance](https://www.uspto.gov/trademarks/search/comprehensive-clearance-search-similar-trademarks)

### Canadian and Australian register screening

On 2026-12-24, the Canadian Trademarks Database returned zero records for
`"PAIRFINDER" OR "PAIR FINDER" OR "PAIR-FINDER"` in the Trademark field with no additional
filters. The same field returned one registered result for the control `"APPLE SPOTLIGHT"`
(application 2142207). A separate query for `"FINDER"` in Trademark with `APPLE` in Current
owner name also returned zero records under those filters.
[Canadian Trademarks Database](https://ised-isde.canada.ca/cipo/trademark-search/srch)
· [Canadian control record 2142207](https://ised-isde.canada.ca/cipo/trademark-search/2142207)

IP Australia's Advanced Search returned zero results for `PAIRFINDER` using **Exact
(non-wildcard)** in the Word field. Searches for `PAIR FINDER` and `PAIR-FINDER` using
the Word phrase field also returned zero. Each query left the status group at All and
the class filter blank. The control `APPLE` returned 837 records using the same Word
matching option as `PAIRFINDER`.
[Australian Trade Mark Search](https://search.ipaustralia.gov.au/trademarks/search/advanced)
· [IP Australia search guidance](https://www.ipaustralia.gov.au/trade-marks/search-existing-trade-marks/)

These results cover the selected register queries. Formal clearance still needs
to account for similar marks, unregistered use and the final logo in the intended
markets.

### Public app catalog screen

On 2026-12-21, Apple's public Search API returned no title using PairFinder,
Pair Finder, or Pair-Finder in the returned U.S. and U.K. results. The queries
used each spelling with `desktopSoftware` and `software`, with a limit of 100
results per query. The Mac queries returned 5, 32 and 36 results in the U.S.
and 2, 32 and 36 in the U.K., respectively. The Mac control query for
Commander One returned its published file manager listing in both stores.
Availability in App Store Connect, App Review, and trademark clearance
remain separate release checks.
[Apple Search API](https://performance-partners.apple.com/search-api)
· [Commander One in the U.S.](https://apps.apple.com/us/app/commander-one-file-manager/id1035236694?mt=12)
· [Commander One in the U.K.](https://apps.apple.com/gb/app/commander-one-file-manager/id1035236694?mt=12)
· [App Store Connect name rules](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app)

Google Play has two relevant public listings. Simplified Media LLC uses the
exact name **PairFinder** for a copper cable reference and DSL toolkit. The
Crystal Mobi uses **Pair Finder** in the title of its Bluetooth scanner.
Both listings belong in the review of existing software names, alongside
Path Finder in the desktop file-manager market.
[PairFinder by Simplified Media](https://play.google.com/store/apps/details?id=net.simplifiedmedia.pairfinder)
· [Bluetooth scanner Pair Finder](https://play.google.com/store/apps/details?id=com.tcm.Bluetoothpair.bluetoothfinder.connector)

### Existing use of the exact name on desktop

On 2026-12-23, Simplified Media LLC's published terms identified **PairFinder**
and related names and logos as its trademarks. The product is a telecom field
reference with a verified Google Play listing. Its own changelog records
desktop browser installation beginning with its 2026-10-26 entry and refers
to a Windows Microsoft Store version in its 2026-11-12 and 2026-12-22 entries.
A direct Microsoft Store listing was not verified. These sources establish a
publisher claim and reported desktop distribution in a different software
category. They leave registration status, priority and the scope of any rights
unverified. Include this product's use of the exact spelling in the desktop
brand review. [Publisher terms](https://pairfinder.simplifiedmedia.net/legal/terms.html)
· [Publisher changelog](https://pairfinder.simplifiedmedia.net/pages/changelog.html)
· [Google Play listing](https://play.google.com/store/apps/details?id=net.simplifiedmedia.pairfinder)

BugSwarm's public repository calls part of its CI build-pair mining tool
`PairFinder`. Its documentation presents this as a component name within
BugSwarm. Include it as an existing software use when reviewing search
discoverability. [BugSwarm Miner](https://github.com/BugSwarm/bugswarm#miner)

### German register screening

On 2026-12-24, DPMAregister Basic Search returned zero records for `PairFinder`
and the quoted phrase `"Pair Finder"` in the Mark field. The German national,
EU and international datasets were selected, with no class or status filter.
It also returned zero records for `Finder` in the Mark field with `Apple` in the
Applicant/Proprietor field. The German office directs users to EUIPO and WIPO
for complete, current results on the EU and international records indexed
there. Apple's U.S. registration and the exact-name software use still belong
in the review.
[DPMAregister Basic Search](https://register.dpma.de/DPMAregister/marke/basis)
· [German Patent and Trademark Office search guidance](https://www.dpma.de/en/ip-search/search-for-ip-rights/search-for-trade-marks)

### Swiss register and UK opposition evidence

On 2026-12-24, Swissreg's Trade marks IP rights search returned zero records for
the quoted queries `"PairFinder"`, `"Pair Finder"` and `"Pair-Finder"` with no
additional filters. The control `"FINDER"` returned 170 entries across the
Swiss and international-registration datasets. One result was the active
Swiss designation of Hive Empire Pty Ltd's international **FINDER**
registration 1447100, which lists Classes 9 and 42 among its classes.
[Swissreg trade mark search](https://www.swissreg.ch/database-client/search/query/trademarks/?lang=en)
· [Swiss Federal Institute of Intellectual Property search guidance](https://www.ige.ch/en/services/digital-resources/databases-and-directories/swissreg/trade-mark-database/help-with-the-trade-mark-database/the-search-function)

In its 1 June 2023 decision O/0505/23, the UK Intellectual Property Office
records Hive Empire relying on the UK designation of registration 1447100
and three other marks against Findr Global's stylized **findr** application.
The decision refused most of the application, including certain business
networking and communications software. It allowed specified online
community and marketplace services to proceed. The decision concerned
the marks and goods and services in that case. Include Hive Empire's marks
and their current scope in the review of PairFinder's intended software
and services.
[UK IPO decision O/0505/23](https://www.ipo.gov.uk/t-challenge-decision-results/o050523.pdf)

The French DATA INPI interface showed the submitted `PairFinder` query and
filters without a result count. The Benelux register displayed zero for the
PairFinder variants and the `PHILIPS` control, so its results remain unverified.
Direct EUIPO and UK name searches also remain unverified.
[French DATA INPI trade mark search](https://data.inpi.fr/recherche_avancee/marques)
· [Benelux Trademarks Register](https://www.boip.int/en/trademarks-register)
· [EUIPO search guidance](https://www.euipo.europa.eu/en/help-centre/tm/faq-search-availability)
· [UK Intellectual Property Office](https://www.gov.uk/search-for-trademark)

### Branding guardrails

1. Use original two-pane artwork. Avoid the Finder face, a face-derived “F,” and Finder-like colors
   and gradients.
2. Lead with PairFinder and its features. Avoid “Finder for …” taglines or wording that suggests an
   Apple product, a macOS component or Apple endorsement. Keep factual compatibility copy secondary.
3. Present PairFinder as one word and keep Finder out of standalone branding and taglines.

## Logo direction

**Selected: version 2 — a dark tile with two symmetric rounded rectangles separated by a cyan light
seam** (decided 2026-12-19; to be refined later).

Design intent, consistent with the branding guardrails above:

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

On macOS 27.2.1, `sips -s format png` reproduced both checked-in 1024-pixel
exports byte for byte from their SVG masters. The masters draw four rectangles
with inline colors and have no external asset or font references. The macOS
packager builds its icon from the dark export.
[Build script](../../prototypes/mac-shell/build-app.sh)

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

Registrar availability and pricing require a separate check. The registry results describe package and
domain records only.

## U.S. icon comparison

The current dark SVG uses two upright rounded rectangular outlines on either
side of a cyan bar. On 2026-12-21, the USPTO search returned 40 live records for
the two-rectangle design code in classes 009 or 042 with file-related goods
or services containing management, browsing or organization terms.
[PairFinder icon master](../../assets/brand/pairfinder-icon-v2-dark.svg)
· [USPTO geometric codes](https://tmdesigncodes.uspto.gov/category/26)
· [USPTO design search guidance](https://www.uspto.gov/trademarks/search/design-search-codes)

```text
DC:261113 AND LD:true AND IC:(009 OR 042) AND GS:(file AND (manag* OR brows* OR organiz*))
```

| Record examined | Software and design described in the filing |
| --- | --- |
| Saison Technology | File transmission and data management software. Eight slanted segments form a numeral 8. [USPTO 79157150](https://tmsearch.uspto.gov/search/search-results/79157150) |
| Dream Broker | Messaging software. Two arrows trace a single blue rectangle. [USPTO 79383290](https://tmsearch.uspto.gov/search/search-results/79383290) |
| Microsoft | Messaging and file sharing software. Overlapping shapes and circles sit behind a square with a T. [USPTO 88351249](https://tmsearch.uspto.gov/search/search-results/88351249) |
| Atlassian | Project tracking, project management and content sharing software. Two angled shapes form an A. [USPTO 87573553](https://tmsearch.uspto.gov/search/search-results/87573553) |

The four filing descriptions show different overall forms from PairFinder's
side-by-side pane outlines. The search covers one design code and selected
federal records. The launch review still needs a broader design and name
comparison, including relevant unregistered uses and the intended launch
markets. [USPTO clearance guidance](https://www.uspto.gov/trademarks/search/comprehensive-clearance-search-similar-trademarks)

### Published macOS file manager icons

The vendor-published artwork checked on 2026-12-21 provides two comparisons in
the same product category as PairFinder.

| Product | Published artwork | Relevance to the review |
| --- | --- | --- |
| Marta | A fox in front of a rounded tile divided into orange-red and yellow halves. The developer also documented a past design drawn as a split-pane file manager. [Current download artwork](https://marta.sh/download/) · [Earlier design announcement](https://marta.sh/blog/lots-of-updates/) | Compare the current central divide and the earlier literal two-pane motif with PairFinder's outlined panes and cyan seam. |
| Path Finder | A dark compass dial with a white pointer over a blue folder. [Cocoatech product page](https://cocoatech.io/) | Include the complete brand in the formal review given the shared `Finder` wording and overlapping dual-pane file-management use. |

The review should cover the PairFinder name with the complete icon as they
would appear together in the Dock, download page, and store listing.
[PairFinder icon master](../../assets/brand/pairfinder-icon-v2-dark.svg)
