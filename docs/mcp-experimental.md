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

The Unix host advertises list, filename search, and preview. Preview reports the
type and byte size of one regular file using a metadata lookup. Listings and
searches report truncation. Both return up to 1,000 results. Search visits up to
10,000 entries and 64 directory levels. The host rejects `--allow-content` and
does not open files for content reads. Write, disk usage and duplicate detection
tools remain unavailable.

Each request uses one grant from path resolution through response validation.
Requests use the configured root path or its canonical path at grant time.
Child directories are opened relative to pinned parent descriptors
with no-follow and directory-only flags. A preview inspects its target without
following links. Lists and searches can report symlink names as directory entries.
Directories and preview targets on a different device are rejected.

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
image under a granted root. The stdio host rejected a direct list request into
that volume, and a search from the granted root returned none of its contents.

The SDK tests exercise a subprocess over stdio for list, search, metadata preview,
and revocation. They exercise cancellation using a controlled reader. Embedders
using `Server::with_reader` must supply a trusted reader that enforces its own
authorization and limits.
