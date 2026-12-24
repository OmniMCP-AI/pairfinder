# PairFinder Windows shell prototype

PairFinder opens two independent folders through the shared Rust listing core. The WinForms shell owns file associations, the Explorer handoff, clipboard and native file drag and drop.

## Run on Windows

Use Rust stable and the .NET 8 SDK with the Windows Desktop Runtime. From PowerShell at the repository root, run:

```powershell
cargo build --no-default-features --bin pairfinder-list
dotnet build prototypes/windows-shell
Copy-Item target/debug/pairfinder-list.exe prototypes/windows-shell/bin/Debug/net8.0-windows/
```

Open `prototypes/windows-shell/bin/Debug/net8.0-windows` in Explorer and double-click `PairFinder.Windows.exe`. Keep the executable, its .NET build files, `pairfinder-list.exe`, and `LICENSE` together if you move the app folder. To run from separate build locations, use `dotnet run --project prototypes/windows-shell -- target/debug/pairfinder-list.exe`.

Each pane starts at your user profile. Enter an absolute local folder path with no junctions or symbolic links to browse it. Use Enter or double-click on a folder to navigate, and Enter or double-click on a file to launch its Windows default handler. F5 refreshes and Alt+Up goes to the parent folder.

Select a file and use Ctrl+C and Ctrl+V across panes, or choose **Copy to other pane**. You can also drag a file between panes or between PairFinder and another Windows app that supports file drops. Drops in a pane land in its current folder. Each transfer copies one regular local file and refuses a name collision. Folder transfers, moves between panes, overwrites and network shares are unsupported in this prototype.

Use **Show in Explorer** or Ctrl+E to reveal the selected item. Explorer shows the actions and Send To targets available on that machine. PairFinder changes no associations or Send To settings.

To add PairFinder as an optional Send To target, open `shell:sendto` in Explorer and create a shortcut with this target. Use the absolute path to your copy of `PairFinder.Windows.exe`.

```text
"C:\path\to\PairFinder.Windows.exe" --select
```

Send one regular local file to the shortcut. Windows appends the selected path, and PairFinder starts with its folder open and the file highlighted in the left pane. The file and its contents stay in place. Each launch accepts one file path. Remove the shortcut to remove this entry from Send To. [How Explorer passes the file to a Send To shortcut](https://devblogs.microsoft.com/oldnewthing/20170403-00/?p=95885).

Select one file and press Delete or choose **Safe Delete** in the file context menu. PairFinder moves eligible files into the private NTFS store at `%LOCALAPPDATA%\PairFinder.Recovery`. Safe Delete accepts one regular file on that drive with permissions limited to the current account, Windows system and local administrators. If the store or move is unavailable, the file stays in its original location. Files in Recovery continue to occupy disk space.

Open **Recovery** from the menu, including after relaunch, to view original paths. Select a record and choose **Restore** to return it to the original path or **Restore As…** to choose an unused path in an existing folder on the same drive. When an item occupies the destination, PairFinder preserves both files and leaves the record available for another restore attempt. Recovery refuses junctions and symbolic links in source and destination paths.

## Automated check

```powershell
dotnet run --project prototypes/windows-shell -- --smoke target/debug/pairfinder-list.exe
```

The Windows CI job compiles the shell, records the runner OS and calls the listing, copy and Recovery code used by the window. Its temporary fixture covers independent folder listings, Unicode names, copy contents, destination conflicts, restore from a reopened Recovery store, alternate restore, and refusal of files with shared permissions. It checks a linked restore path when the runner can create symbolic links.

The job also launches the WinForms prototype twice with a private fixture and Recovery store. Targeted keyboard messages exercise pane navigation and Safe Delete. When the runner clipboard starts empty, they also test Ctrl+C and Ctrl+V with the Windows file clipboard. The check calls the WinForms drop handler with file-drop data and confirms that a repeated drop preserves both files. The second process uses the Recovery menu and Restore button. CI removes the fixture after both launches.

In a separate step, CI registers a disposable extension and Open handler under the runner account. A targeted Enter message opens the selected fixture file through the Windows shell. The check logs the registered shell verbs and requires the handler to report the exact received path, including spaces and Unicode. It removes its two registry keys and temporary files and stops any fixture processes still running. The temporary extension leaves existing file associations untouched.

The context-menu CI step resolves a disposable file in the Windows Shell folder namespace, lists the file's verbs, and invokes a fixture context-menu verb. The receiver must acknowledge the exact path. This step exercises the registered verb through Windows Shell automation. Explorer selection requires the interactive desktop check below.

The launch and Send To CI step stages the app and listing worker together. It first starts the app with no arguments from a different folder and checks that both panes show the user profile. It then installs a uniquely named shortcut in the runner account's Send To folder and uses the Windows Shell to drop a fixture file on it. The new PairFinder window must show the exact folder and highlight the selected filename, including spaces, Unicode, and brackets. The check verifies that both fixture files keep their original contents, stops the fixture processes, and removes the shortcut and temporary files.

The interactive checks cover physical keyboard and mouse input, drag and drop between applications, launching an existing default app, and Explorer's visual context menus and Send To targets.

## Interactive conformance for [PF-805](https://github.com/OmniMCP-AI/pairfinder/issues/38)

On a disposable GitHub-hosted Windows Server 2025 Datacenter runner (build 26100, interactive session 2), OS input opened both fixture folders and navigated a subfolder with Enter. Ctrl+C and Ctrl+V copied the Unicode fixture file between panes. Native drag and drop copied files between panes and in both directions with a separate WinForms fixture process, preserving the source files and their contents. Delete moved the fixture file to private Recovery, and a fresh PairFinder process restored it. The check stopped the fixture processes and removed the temporary files. [Hosted Windows gesture probe](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50749230357/job/156602067423)

On the same hosted Windows edition and build, a separate probe selected a Unicode fixture file directly in Explorer. UI Automation and Windows Shell automation both confirmed the exact selection. Shift+F10 opened the compact menu with **Open**, **Open with**, and **Show more options**. The probe closed the Explorer window and removed its fixture. [Hosted compact menu probe](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50750691325/job/156606713089)

A follow-up stopped before invoking **Show more options** when the window and menu checks could not verify the target. A fresh probe verified the exact file under the pointer and used Shift+right-click. Explorer's classic menu showed **Open**, **Open with**, and **Send to**. Both probes closed their Explorer windows and removed their fixtures. The automated Shell drop check above covers the handoff to the installed PairFinder shortcut. [Hosted menu action attempt](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50751381943/job/156608893019) · [Hosted classic menu probe](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50752104173/job/156611143034)

An earlier hosted test of PairFinder's Ctrl+E opened the fixture folder and reported zero selected files through Windows Shell automation and UI Automation. [Hosted Reveal failure](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50742651683/job/156581237385)

After the Reveal fix, Ctrl+E selected the exact file with Unicode, spaces and brackets on Windows Server 2025 Datacenter (build 26100, interactive session 2). Windows Shell automation independently confirmed it as the sole selection, listed **Open** and **Open with**, and invoked the fixture context-menu verb. The receiver reported the exact file path. The check closed the fixture Explorer window, verified that the fixture processes had stopped, and removed the temporary associations and files. [Hosted Ctrl+E and Shell verb check](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50754804201/job/156619760498)

On a disposable GitHub-hosted Windows Server 2025 Datacenter runner (build 26100), Shift+right-click opened Explorer's classic menu for the exact Unicode fixture file. Choosing the fixture PairFinder shortcut from **Send to** opened the containing folder and highlighted the exact file in PairFinder's left pane. The source and its sibling each retained their original bytes. The job closed the owned Explorer window, stopped the staged app, and removed the shortcut, fixture and build outputs. [Hosted visual Send To check](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50799529031/job/156769799136)

On the same Windows edition and build, native Ctrl-copy drags transferred a Unicode fixture file from Explorer into the target PairFinder pane's folder and a separate fixture file from PairFinder onto the verified Explorer folder background. Each destination file matched its source byte for byte. The source, unrelated sibling and existing destination file stayed unchanged in each check. Both jobs verified that their owned Explorer windows closed and staged processes stopped, then removed their fixtures and build outputs. [Explorer into PairFinder](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50801251908/job/156775647864) · [PairFinder into Explorer](https://github.com/OmniMCP-AI/pairfinder/actions/runs/50802879252/job/156781195093)

Record the Windows edition, version and build, for example with
`Get-CimInstance Win32_OperatingSystem | Select-Object Caption, Version, BuildNumber`.

From an interactive Windows desktop, build the prototype with `dotnet build prototypes/windows-shell` and run the Explorer selection fixture in PowerShell 7:

```powershell
./prototypes/windows-shell/CheckShellHandoff.ps1 -Stage explorer `
  -App prototypes/windows-shell/bin/Debug/net8.0-windows/PairFinder.Windows.exe `
  -Worker target/debug/pairfinder-list.exe
```

The fixture drives Ctrl+E, requires a new Explorer window to report the exact selection, and invokes the fixture verb on that selection. It reports what Explorer selected if the check times out and closes any fixture window it finds.

Use a unique temporary folder with `left` and `right` subfolders and plain text fixtures.

| Check | What to record |
| --- | --- |
| Double-click the staged app in Explorer. Enter both fixture paths, browse a subfolder and open a text file with Enter. | Whether both panes opened, their fixture locations and the default handler that opened. |
| Reveal the text file and use Explorer's context menu. On Windows 11, check **Show more options** if needed. Choose a disposable local **Send to** target, such as a ZIP beside the fixture if offered. | Whether Explorer selected the file, the observed Open/Open With verbs, the Send To target chosen, and whether the output preserved the name and contents of the selected file. |
| Add the optional PairFinder shortcut above, send a fixture file to it from Explorer, and remove the shortcut after the check. | Whether PairFinder opened the file's folder in the left pane and highlighted the exact file. |
| Drag a file from one pane to the other and an Explorer file into a pane. Drag a separate file out to an Explorer fixture folder. | Which drops copied, the destination contents, and whether the sources remained. |
| Use Ctrl+C and Ctrl+V across panes, then repeat the paste. | Whether the first copy succeeded and the conflict preserved both files. |
| Safe Delete a fixture file, close the shell, relaunch and restore it from **Recovery**. Repeat with a newly created file at the original path and use **Restore As…**. | Whether Recovery found the original path after relaunch, both restore paths preserved content and the conflict preserved the new file. |

Record failures and unsupported operations with the OS details and the observed results. Restore any test records still in Recovery. Close the test window and fixture files, then remove the temporary fixture and any disposable Send To output you created.
