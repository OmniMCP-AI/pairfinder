# Experimental MCP host

This prototype remains under development and is unsuitable as a security boundary.
The host is disabled in default builds. For developer evaluation with a disposable
fixture, run
`cargo run --features experimental-mcp --bin pairfinder-mcp -- --root PATH`
to grant metadata access to one local root over standard input and output.
Stopping the process revokes its grant.
On Unix, `SIGUSR1` revokes it while keeping the connection open. An embedding
application can call `Access::revoke` with the registered path or the canonical
path at grant time. Revocation uses that registration even if a link later
points somewhere else. Overlapping grants are rejected.

The Unix host offers list, filename search, metadata preview, disk usage, and
exact duplicate detection over read-only tools. Preview reports the type and
byte size of one regular file. Listings and searches return up to 1,000 results
and report truncation. Search visits up to 10,000 entries and 64 directory levels.

Add `--allow-spring-cleaning-v1` to expose the saved Spring Cleaning review that
groups drafts together. The flag grants this recipe on the configured root for
the connected stdio client. The tool `spring_cleaning_review_v1` takes no inputs
and returns relative names, file sizes, review reasons, and suggested locations
based on filenames and metadata. It visits at most 1,000 entries across six
levels and reports up to 100 entries within a 16 KiB path budget. Review results
identify scan limits and omitted details. Applying file changes remains a native
Spring Cleaning action.

For an embedded connection, create a `SpringCleaningV1Grant` with the explicitly
approved folder and attach it to that client's `Server` using
`with_spring_cleaning_v1`. `SpringCleaningV1Grant::revoke` hides this capability
and invalidates its calls. `SIGUSR1` revokes both grants on the stdio host. The
approval is specific to this version and workflow. A later version or new
capability requires its own explicit approval.

Enable exact duplicate detection explicitly with
`pairfinder-mcp --root PATH --allow-duplicates`, or call
`Access::grant_with_duplicates` when embedding. The scanner reads files locally to verify duplicates.
Results contain counts, sizes, and relative names. Raw content preview and
`--allow-content` remain unavailable.

Both disk tools take a directory `path` and a numeric `limit` for result details.
They use the same counting and byte comparison as the local tools. Both scan up
to 10,000 entries and 64 directory levels, and duplicate verification reads up
to 256 MiB per request.

- `disk_usage` returns `status`, `totals`, and immediate-child `entries`. Names
  are arrays of filename bytes. Totals include logical and allocated bytes,
  file and entry counts, and a gap count.
- `find_duplicates` returns `complete`, `limit`, `entries_scanned`, skipped
  counts, potential and verified extra bytes, and `group_count`. Each group
  includes file size, file count, and up to eight scan-relative paths.

A partial scan reports observed totals and groups, including work completed
before a scan limit or an unreadable entry. The separate `truncated` field
indicates omitted result details. The host caps each response at 100 child
entries or groups and 16 KiB of raw filename or path bytes before JSON encoding.
A `limit` of zero returns only the summary. A cancelled request discards its
response.

Each request uses one grant from path resolution through response validation.
Requests use the configured root path or its canonical path at grant time.
Child directories are opened relative to pinned parent descriptors
with no-follow and directory-only flags. A preview inspects its target without
following links. Lists, searches, and disk usage can report symlink names as
directory entries. The disk tools skip symlink targets and entries on another
device. Duplicate detection also skips files with multiple hard links and
macOS Finder aliases. Direct directory requests and preview targets on another
device are rejected.

Workers check cancellation and revocation between entries and discard a response
if a directory used in it has observably moved or changed identity. An observed
change to the granted root invalidates that grant. The server rechecks cancellation
and the original grant after serializing the response. At most four blocking
operations run concurrently. The request handler stops waiting when cancellation
arrives, while the worker holds its slot until it exits. A filesystem operation
already blocked in the kernel can delay that exit.

The filesystem checks observe a live tree. Changes between observations, transient
moves restored before validation, and same-device mounts can evade these checks.
The final check in the server handler does not cover the transport's subsequent
delivery of the response. A local macOS check used a disposable mounted disk
image under a granted root. The stdio host rejected direct list and disk tool
requests into that volume. Search and disk scans from the granted root skipped
its contents.

The SDK tests exercise list, search, metadata preview, disk usage, duplicate
detection, and revocation over stdio. They also exercise partial results, denied
roots and cancellation. Embedders using `Server::with_reader` must supply a
trusted reader that enforces its own authorization and limits. The disk tools
require a server built with `Access` grants.
