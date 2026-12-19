# macOS shell prototype

The provisional SwiftUI shell browses two independent filesystem locations using
the Rust listing core. It is not yet a release-ready application. From the
repository root, build the adapter and run the shell:

```sh
cargo build --bin pairfinder-list
swift run --package-path prototypes/mac-shell MacShellSpike
```

The shell finds `target/debug/pairfinder-list` relative to the current directory.
Set `PAIRFINDER_LIST` to an absolute adapter path to run it elsewhere. Each pane
has an editable path, back and forward history, parent, refresh and `/Volumes`
buttons. Tab switches panes, arrows move through rows, Return or Command-O opens
the selection, and Command-Left/Right, Command-Up and Command-R navigate or
refresh the active pane. Double-click also opens a selection. Directory reads
run outside the UI process; failures appear in the affected pane. A newer request
supersedes a slower result. Filenames that are not valid UTF-8 are not displayed.

The shell choice remains provisional. Real-device checks are still needed for
focus, VoiceOver, keyboard navigation, Finder handoffs and a disconnected share,
as well as the large-directory performance targets in issue #3. Listing currently
waits for the complete directory before showing rows; a stuck filesystem request
may leave its adapter process running until the filesystem responds. The shell
does not yet implement file operations, preview or Finder integration.
