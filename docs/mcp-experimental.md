# Experimental MCP host

This work is incomplete and must not be treated as a security boundary or released.
Run the host explicitly with `pairfinder-mcp --root PATH` to grant metadata access
to one local root over standard input and output. Nothing starts the host automatically. Stopping the
process revokes its grant; on Unix, sending it `SIGUSR1` also revokes the grant
while keeping the connection open. An embedding application can call `Access::revoke`.
Overlapping roots are rejected.

The server advertises list and filename search on Unix. It does not offer preview,
writes, disk usage, or duplicate detection. Listings and searches report
whether they were truncated; list and result counts are capped at 1,000, search
visits at most 10,000 entries and 64 directory levels. Search does not descend into
symlinks. A cancelled request is checked between directory entries, but cannot interrupt a filesystem
operation already blocked in the kernel. Revocation invalidates an in-flight grant;
workers check it between operations, but cannot interrupt a blocked system call.
At most four blocking operations are admitted per server; further calls receive a
busy error. The permit stays held until the worker exits, even after cancellation.

Content preview is disabled because a device substituted before an ordinary readable
open could invoke its driver before the opened descriptor can be checked. The host
rejects `--allow-content`; `Access::preview` returns an unsupported error even if
the legacy content flag passed to `Access::grant` is true. A future implementation
needs a platform-supported way to open only a regular file without this race.

The client tests exercise protocol calls and grant revocation. A controlled reader
test also verifies that an in-flight MCP cancellation reaches the reader; the core
tests separately exercise cancellation while searching. This does not verify interruption
of a blocked filesystem call. Embedders using `Server::with_reader` must supply a
trusted implementation that enforces its own authorization, bounds and cancellation;
the server does not impose the `Access` grant policy on custom readers. On Unix, workers compare
the granted directory descriptor with the requested root's device and inode and
invalidate the grant if a replacement is observed. Directory traversal opens each
component relative to the pinned parent with no-follow and directory flags, checks
the opened descriptor, and rejects directories on a different device. This does not
make root identity checks atomic with subsequent filesystem operations, detect a swap
that is restored between checks, detect same-device bind mounts, or stop an already
opened descendant from being moved outside the root during a request. Concurrent
replacement, moves and mount changes therefore remain unresolved before this
implementation can be trusted. Different-device mount rejection has not been tested
with an actual mount in these fixtures.
