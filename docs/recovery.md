# Recovery core slice

The Unix recovery API moves individual regular files into a dedicated, existing,
user-selected owner-only directory on the same volume. It records the original
absolute path before moving and can enumerate and restore items after restart.
Restore takes an explicit destination and refuses an existing entry, including
symlinks; callers can choose another name. Same-volume moves do not free space.
There is no permanent deletion, automatic purge, system Trash fallback, copy
across volumes, batch interface, or application UI in this slice.

The caller must authorize paths, protect path ancestors and the recovery area
against concurrent renames or modification, and ensure platform ACLs also keep
the area private. Mode and owner checks do not establish ACL privacy. File and
directory descriptors and exclusive rename prevent destination replacement, but
cannot make an inode check and rename of the source name one atomic operation.
If another process swaps an entry during a move or restore, the wrong entry may
be moved. An identity mismatch is reported after the rename and the moved entry
is left in place for manual inspection. Another same-user process can still
change files through open handles or interfere between checks. Recovery is not a
backup. No automatic rollback attempts to overwrite a name after an ambiguous
outcome.

Records are synced before the move; an error or interruption can leave an empty
record or an item in recovery even when the call reports failure. Inspect the
recovery directory and original destination before retrying. The API does not
remove empty records. Durability depends on filesystem support for directory
sync and atomic exclusive rename. Missing volumes, access failures and full
filesystems return errors; callers must offer another protected same-volume
destination or cancellation and communicate ambiguous outcomes.

Enumeration uses the open recovery directory and reports damaged records
individually alongside healthy records. Unrelated filenames are ignored. Before
enumeration and mutations the API checks whether the chosen path still names the
open directory; it checks again after renames. These checks cannot prevent a
concurrent relocation between checks. A post-rename error explicitly reports an
ambiguous outcome, the record ID, the last known recovery location, and, for a
restore, the destination. A relocated directory may no longer be at that path.
