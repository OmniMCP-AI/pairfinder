import Foundation
import PaneNavigation
import SwiftUI

struct ExactDuplicatesRequest: Identifiable {
    let id = UUID()
    let root: Data
}

private struct ExactDuplicatesReport: Decodable {
    struct Group: Decodable {
        let fileBytes: UInt64
        let fileCount: Int
        let paths: [String]
    }

    struct Failure: Decodable {
        let path: String
        let message: String
    }

    let complete: Bool
    let limit: String?
    let entriesScanned: Int
    let potentialBytes: UInt64
    let verifiedBytes: UInt64
    let groupCount: Int
    let groups: [Group]
    let skipped: [String: Int]
    let errors: [Failure]

    var exclusions: [String] {
        [
            ("symlinks", "symbolic links"),
            ("hard_links", "hard-linked paths"),
            ("aliases", "Finder aliases"),
            ("other", "special files"),
            ("other_volumes", "other-volume entries"),
            ("depth_limit", "folders beyond the depth limit"),
            ("unavailable", "unavailable or changed entries"),
        ].compactMap { key, label in
            guard let count = skipped[key], count > 0 else { return nil }
            return "\(count) \(label)"
        }
    }
}

struct ExactDuplicatesSheet: View {
    let request: ExactDuplicatesRequest
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var report: ExactDuplicatesReport?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Exact Duplicates").font(.headline)
            Text(String(decoding: request.root, as: UTF8.self))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            if let report {
                results(report)
            } else if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
                Spacer()
            } else {
                ProgressView("Scanning this folder and its subfolders…")
                Spacer()
            }

            HStack {
                Spacer()
                Button(report == nil && error == nil ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(minWidth: 600, minHeight: 420)
        .onAppear(perform: scan)
        .onDisappear { worker.cancel() }
    }

    private func results(_ report: ExactDuplicatesReport) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("\(report.groupCount) verified groups · \(report.entriesScanned) entries scanned")
                .font(.subheadline.weight(.semibold))
            Text("Matching samples: \(bytes(report.potentialBytes)) in potential duplicates")
            Text("Byte-for-byte matches: \(bytes(report.verifiedBytes)) in verified duplicates")
            Text("Both totals count logical bytes beyond one file per group. Disk space recovered can differ.")
                .foregroundStyle(.secondary)
            if !report.complete {
                Text(report.limit.map { "Partial scan · Reached \($0)." } ?? "Partial scan · Some entries could not be checked.")
                    .foregroundStyle(.secondary)
            }
            if !report.exclusions.isEmpty {
                Text("Skipped \(report.exclusions.joined(separator: ", ")).")
                    .foregroundStyle(.secondary)
            }
            if report.groupCount > report.groups.count {
                Text("Showing the \(report.groups.count) groups with the most duplicate bytes.")
                    .foregroundStyle(.secondary)
            }

            List {
                ForEach(report.errors.indices, id: \.self) { index in
                    let failure = report.errors[index]
                    Text("\(failure.path) — \(failure.message)")
                        .foregroundStyle(.secondary)
                }
                ForEach(report.groups.indices, id: \.self) { index in
                    let group = report.groups[index]
                    Section(header: Text("\(group.fileCount) files · \(bytes(group.fileBytes)) each")) {
                        ForEach(group.paths.indices, id: \.self) { pathIndex in
                            Text(group.paths[pathIndex]).textSelection(.enabled)
                        }
                        if group.fileCount > group.paths.count {
                            Text("\(group.fileCount - group.paths.count) more files in this group")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if report.complete && report.groups.isEmpty {
                    Text("No byte-identical files found.")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func bytes(_ count: UInt64) -> String {
        guard let value = Int64(exactly: count) else { return "\(count.formatted()) bytes" }
        return ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    private func scan() {
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_DUPLICATES"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-duplicates").path
        worker.submit(executable: executable, arguments: [request.root, Data("--preview".utf8)]) { result in
            do { report = try JSONDecoder().decode(ExactDuplicatesReport.self, from: result.get()) }
            catch { self.error = error.localizedDescription }
        }
    }
}
