import SwiftUI

private let launchTime = ProcessInfo.processInfo.systemUptime

@main
struct MacShellSpike: App {
    init() { _ = launchTime }

    var body: some Scene {
        WindowGroup("PairFinder shell spike") {
            ShellView()
                .frame(minWidth: 700, minHeight: 400)
        }
    }
}

private struct ShellView: View {
    @State private var leftSelection: Int? = 0
    @State private var rightSelection: Int? = 0
    @State private var showPreview = true
    @FocusState private var focusedPane: Pane?

    private enum Pane: Hashable { case left, right }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("100,000 synthetic rows per pane")
                Spacer()
                Button(showPreview ? "Hide Preview" : "Show Preview") {
                    showPreview.toggle()
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            }
            .padding(8)
            HSplitView {
                pane("Left", selection: $leftSelection, pane: .left)
                pane("Right", selection: $rightSelection, pane: .right)
                if showPreview {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Preview").font(.headline)
                        Text("\(focusedPane == .right ? "Right" : "Left") selection")
                        Text(rowName((focusedPane == .right ? rightSelection : leftSelection) ?? 0))
                        Text("Synthetic metadata only; no file is opened.")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding()
                    .frame(minWidth: 180, maxWidth: 260, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    private func pane(_ title: String, selection: Binding<Int?>, pane: Pane) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.headline).padding(8)
            List(selection: selection) {
                ForEach(0..<100_000, id: \.self) { index in
                    Text(rowName(index))
                        .tag(index)
                        .onAppear {
                            if index == 0 && pane == .left {
                                let elapsed = ProcessInfo.processInfo.systemUptime - launchTime
                                print(String(format: "First row appeared: %.3f s after app initialization", elapsed))
                                fflush(stdout)
                            }
                        }
                }
            }
            .focused($focusedPane, equals: pane)
            .accessibilityLabel("\(title) pane")
        }
        .frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
    }
}

private func rowName(_ index: Int) -> String {
    String(format: "Item %06d.txt", index + 1)
}
