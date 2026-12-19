# macOS shell spike

This is a disposable SwiftUI/AppKit-backed UI experiment, not the file manager.
It displays two independent lists of 100,000 generated names, a selection in
each pane, and a collapsible synthetic preview. Tab and arrow-key behavior,
focus indication and selection should be checked interactively. Toggle preview
with the button or Shift-Command-P. It does not enumerate files, open files,
or implement Finder integration.

On a Mac with Xcode installed, from this directory:

```sh
swiftc -parse-as-library -O Sources/MacShellSpike/MacShellSpike.swift -o /tmp/pairfinder-shell-spike
/tmp/pairfinder-shell-spike
```

Close the window or stop the process when finished; remove the binary afterwards.
The printed first-row time starts at SwiftUI `App` initialization, not process
launch, and `onAppear` is not proof that a frame was displayed or usable.
It may print again when the first row reappears after scrolling.

## Initial evidence and provisional choice

On an Apple M4 with 24 GiB RAM, macOS 27.2.1 (26B131), Swift 6.4, the
optimized source compiled with `swiftc`. One unattended launch reported the
first row's `onAppear` at **1.044 s after app initialization**. The process was
stopped after eight seconds. This single observation is not a benchmark of cold
launch, first usable frame, scrolling, actual disk listings or the release
targets. The log contained two `NSTableView` delegate reentrancy warnings;
their cause and impact remain uninvestigated. `swift build -c release` did not
finish in the initial attempt and was stopped; the direct compiler build above
completed successfully.

SwiftUI is the provisional first choice for this macOS-only spike: it keeps
the shell small and gives access to AppKit where necessary. The spike has not
demonstrated sufficient behavior to make the decision final. Apple SDK and
toolchain terms apply; this prototype adds no third-party library. No legal
conclusion is implied. iced, Slint and custom rendering were not benchmarked;
evaluate them if native list behavior, performance, or future platform needs
cannot be met. Their licensing and distribution implications would need review.

## Remaining acceptance checks

- On a named Mac, measure cold process launch to first displayed usable frame,
  first scrollable row, and responsiveness while scrolling both 100,000-row
  panes. Record method and repeated results. Test a real 100,000-entry folder
  separately, including final listing time and an unreachable share.
- Verify independent keyboard focus, selection, preview collapse and VoiceOver
  navigation; investigate the AppKit warnings. Exercise input methods.
- Implement and test real Finder clipboard and drag-and-drop in both directions,
  including modifiers and drop conflicts; test dragging into an attachment field.
- Test Open With and document any missing native capability. Record actual
  findings and tradeoffs before a human accepts the shell decision.
