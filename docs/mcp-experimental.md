# Experimental MCP host

This work is incomplete and must not be treated as a security boundary or released.
Run the host explicitly with `pairfinder-mcp --root PATH` to grant metadata access
to one local root over standard input and output. Add `--allow-content` only when
content preview is authorized. Nothing starts the host automatically. Stopping the
process revokes its grant; on Unix, sending it `SIGUSR1` also revokes the grant
while keeping the connection open. An embedding application can call `Access::revoke`.
Overlapping roots are rejected to prevent conflicting content permissions.

The server advertises list, filename search, and UTF-8 preview on Unix. It does
not offer writes, disk usage, or duplicate detection. Listings and searches report
whether they were truncated; list and result counts are capped at 1,000, search
visits at most 10,000 entries and 64 directory levels, and preview reads at most
65,536 bytes. Search does not descend into symlinks. A cancelled request is checked
between directory entries or preview chunks, but cannot interrupt a filesystem
operation already blocked in the kernel. Revocation invalidates an in-flight grant;
workers check it between operations, but cannot interrupt a blocked system call.
At most four blocking operations are admitted per server; further calls receive a
busy error. The permit stays held until the worker exits, even after cancellation.

Preview first checks the path and then opens it relative to the granted directory
with `O_NONBLOCK`, checks the opened descriptor is a regular file, and only then
reads. This rejects a FIFO in the tested case, including when the open observes a
FIFO. It does not eliminate a replacement race: a device substituted before open
may invoke its driver before the descriptor can be checked. `O_NONBLOCK` also does
not guarantee prompt regular or block-device I/O on Linux; see [open(2)](https://man7.org/linux/man-pages/man2/open.2.html).
The [macOS open(2) documentation](https://man.freebsd.org/cgi/man.cgi?manpath=macOS+27.0&query=open&sektion=2)
describes the flag, but does not establish an atomic regular-file-only readable
open. Safe handling of untrusted concurrent replacement needs further platform work.

The client tests exercise protocol calls and grant revocation. A controlled reader
test also verifies that an in-flight MCP cancellation reaches the reader; the core
tests separately exercise cancellation while searching. This does not verify interruption
of a blocked filesystem call. Embedders using `Server::with_reader` must supply a
trusted implementation that enforces its own authorization, bounds and cancellation;
the server does not impose the `Access` grant policy on custom readers. On Unix, workers compare
the granted directory descriptor with the requested root's device and inode and
invalidate the grant if a replacement is observed. This does not make the check
atomic with subsequent filesystem operations, detect a swap that is restored between
checks, or constrain nested mount changes. Mount changes and concurrent replacement
therefore remain unresolved before this implementation can be trusted.
