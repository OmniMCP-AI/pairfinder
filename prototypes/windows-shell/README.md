# PairFinder Windows shell prototype

PairFinder opens two independent folders through the shared Rust listing core. The WinForms shell owns file associations, the Explorer handoff, clipboard and native file drag and drop.

## Run on Windows

Use Rust stable and the .NET 8 SDK with the Windows Desktop Runtime. From PowerShell at the repository root, run:

```powershell
cargo build --no-default-features --bin pairfinder-list
dotnet run --project prototypes/windows-shell -- target/debug/pairfinder-list.exe
```

Each pane starts at your user profile. Enter an absolute local folder path with no junctions or symbolic links to browse it. Use Enter or double-click on a folder to navigate, and Enter or double-click on a file to launch its Windows default handler. F5 refreshes and Alt+Up goes to the parent folder.

Select a file and use Ctrl+C and Ctrl+V across panes, or choose **Copy to other pane**. You can also drag a file between panes or between PairFinder and another Windows app that supports file drops. Drops in a pane land in its current folder. Each transfer copies one regular local file and refuses a name collision. Folder transfers, moves, overwrites, network shares and PairFinder's private Safe Delete and restart recovery are unsupported in this prototype.

Use **Show in Explorer** or Ctrl+E to reveal the selected item. Explorer shows the actions and Send To targets available on that machine. PairFinder changes no associations or Send To settings.

## Automated check

```powershell
dotnet run --project prototypes/windows-shell -- --smoke target/debug/pairfinder-list.exe
```

The Windows CI job compiles the shell, records the runner OS and uses the same listing and copy code as the window. The smoke check creates and removes one temporary fixture. It checks independent folder listings, a nested folder and Unicode filename, copy contents, and conflict refusal. It exercises no interactive Windows surface.

## Interactive conformance for [PF-805](https://github.com/OmniMCP-AI/pairfinder/issues/38)

Record the Windows edition, version and build, for example with
`Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber`.
Use a unique temporary folder with `left` and `right` subfolders and plain text fixtures.

| Check | What to record |
| --- | --- |
| Enter both fixture paths, browse a subfolder and open a text file with Enter. | Both pane locations and the default handler that opened. |
| Reveal the text file and use Explorer's context menu. On Windows 11, check **Show more options** if needed. | Whether Explorer selected the file, the observed Open/Open With verbs, and available Send To targets. Exercise a disposable local target, such as a ZIP beside the fixture, if offered. |
| Drag a file from one pane to the other and an Explorer file into a pane. Drag a separate file out to an Explorer fixture folder. | Which drops copied, the destination contents, and whether the sources remained. |
| Use Ctrl+C and Ctrl+V across panes, then repeat the paste. | Whether the first copy succeeded and the conflict preserved both files. |
| Restore a PairFinder Safe Delete after restarting the shell. | Unsupported until Windows private Recovery is implemented. |

Record failures and unsupported operations with the OS details and the observed results. Close the test window and fixture files, then remove the temporary fixture and any disposable Send To output you created.
