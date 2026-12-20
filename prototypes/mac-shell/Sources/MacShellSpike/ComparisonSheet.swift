import Foundation
import PaneNavigation
import SwiftUI

private struct ComparisonReport: Decodable {
    struct Entry: Decodable {
        let path: String
        let status: String
    }

    struct Failure: Decodable {
        let path: String
        let side: String
        let message: String
    }

    let complete: Bool
    let entries: [Entry]
    let errors: [Failure]
}

struct ComparisonSheet: View {
    let leftPath: Data
    let rightPath: Data
    let imagePair: (URL, URL)?
    @ObservedObject var imageOverlay: ImageOverlayModel
    @Environment(\.dismiss) private var dismiss
    @State private var recursive = false
    @State private var verifyContents = false
    @State private var tolerance = "0"
    @State private var exclusions = ""
    @State private var loading = false
    @State private var generation = 0
    @State private var report: ComparisonReport?
    @State private var error: String?
    @State private var worker = ListingWorker()
    @State private var overlayOpen = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compare folders").font(.headline)
            Text("Left: \(display(leftPath))").lineLimit(1).truncationMode(.middle)
            Text("Right: \(display(rightPath))").lineLimit(1).truncationMode(.middle)
            HStack {
                Toggle("Include subfolders", isOn: $recursive)
                    .disabled(loading)
                TextField("Tolerance (seconds)", text: $tolerance)
                    .frame(width: 160)
                    .accessibilityLabel("Timestamp tolerance in seconds")
                    .disabled(loading)
                Spacer()
                Button("Compare", action: compare).disabled(loading || UInt64(tolerance) == nil)
            }
            Toggle("Verify file contents", isOn: $verifyContents).disabled(loading)
            DisclosureGroup("Exclusions") {
                Text("Enter one relative path per line.").foregroundStyle(.secondary)
                TextEditor(text: $exclusions)
                    .frame(height: 60)
                    .accessibilityLabel("Paths to exclude")
                    .disabled(loading)
            }
            Text(verifyContents
                ? "Reads matching regular files. Use folders and volumes you trust."
                : "Compares metadata. File contents remain unverified.")
                .foregroundStyle(.secondary)
            if loading { ProgressView("Comparing…") }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if let report {
                if !report.complete {
                    Text("Some entries could not be inspected or were outside the scan.").foregroundStyle(.secondary)
                }
                List {
                    ForEach(report.errors.indices, id: \.self) { index in
                        let failure = report.errors[index]
                        Text("\(failure.side), \(failure.path): \(failure.message)")
                            .foregroundStyle(.red)
                    }
                    ForEach(report.entries.indices, id: \.self) { index in
                        let entry = report.entries[index]
                        HStack {
                            Text(entry.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Text(entry.status).foregroundStyle(.secondary)
                        }
                    }
                }
            } else {
                Spacer()
            }
            HStack {
                Spacer()
                if let (left, right) = imagePair {
                    Button("Image Overlay…") {
                        imageOverlay.load(left: left, right: right)
                        overlayOpen = true
                    }
                    .disabled(imageOverlay.loading)
                }
                Button(loading ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 540, minHeight: 380)
        .sheet(isPresented: $overlayOpen) { ImageOverlaySheet(model: imageOverlay) }
        .onChange(of: recursive) { _ in report = nil }
        .onChange(of: tolerance) { _ in report = nil }
        .onChange(of: verifyContents) { _ in report = nil }
        .onChange(of: exclusions) { _ in report = nil }
        .onDisappear {
            generation += 1
            worker.cancel()
        }
    }

    private func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8 path: \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    private func compare() {
        guard let seconds = UInt64(tolerance) else { return }
        generation += 1
        let request = generation
        loading = true
        report = nil
        error = nil
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_COMPARE"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-compare").path
        var arguments = [leftPath, rightPath, Data("--tolerance-seconds".utf8), Data(String(seconds).utf8)]
        if recursive { arguments.append(Data("--recursive".utf8)) }
        if verifyContents { arguments.append(Data("--verify-contents".utf8)) }
        for path in exclusions.split(separator: "\n") {
            arguments.append(Data("--exclude".utf8))
            arguments.append(Data(path.utf8))
        }
        worker.submit(executable: executable, arguments: arguments) { result in
            guard generation == request else { return }
            loading = false
            do { report = try JSONDecoder().decode(ComparisonReport.self, from: result.get()) }
            catch { self.error = error.localizedDescription }
        }
    }
}
