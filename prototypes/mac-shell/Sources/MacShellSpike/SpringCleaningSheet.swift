import Foundation
import PaneNavigation
import SwiftUI

struct SpringCleaningRequest: Identifiable {
    let id = UUID()
    let root: Data

    var folder: String? { String(data: root, encoding: .utf8) }
}

private struct CleaningReport: Decodable {
    struct Entry: Decodable {
        let path: [String]
        let status: Status
        let directory: Bool
        let size: Int64?
        let reason: String
        let proposed: [String]?

        var pathBytes: [Data] { path.map { Data($0.utf8) } }
    }

    enum Status: String, Decodable {
        case folder, preserve, missing, uncertain, unavailable, excluded, unchecked
        case archiveCandidate = "archive_candidate"

        var label: String {
            switch self {
            case .folder: return "Folder"
            case .preserve: return "Keep"
            case .missing: return "Expected item missing"
            case .uncertain: return "Uncertain"
            case .unavailable: return "Unreadable"
            case .excluded: return "Excluded"
            case .unchecked: return "Unchecked"
            case .archiveCandidate: return "Archive candidate"
            }
        }
    }

    struct Purpose: Decodable {
        let source: String
        let purpose: String
    }

    let entries: [Entry]
    let limited: Bool
    let savedPurpose: Purpose?
    let suggestedPurpose: String?
    let purposeEvidence: [[String]]
    let purposeError: String?
}

struct SpringCleaningSheet: View {
    let request: SpringCleaningRequest
    let worker: ListingWorker
    var onReview: () -> Void = {}

    private enum Input { case exclusions, refinement }
    @Environment(\.dismiss) private var dismiss
    @FocusState private var input: Input?
    @State private var report: CleaningReport?
    @State private var error: String?
    @State private var loading = false
    @State private var exclusions = ""
    @State private var refinement = ""
    @State private var refinementError: String?
    @State private var draftsWithCustomers = false
    @State private var editingPurpose = false
    @State private var selected: Int?
    @State private var previewOpen = false
    @State private var keptInPlace = Set<[Data]>()

    private var selectedEntry: CleaningReport.Entry? {
        guard let report, let selected, report.entries.indices.contains(selected) else { return nil }
        return report.entries[selected]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Spring Cleaning").font(.headline)
            Text(request.folder ?? "Folder with a non-UTF-8 path")
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text("Local filenames and metadata only. Scans up to 1,000 entries and 6 levels on this volume.")
                .foregroundStyle(.secondary)
            HStack {
                TextField("Exclude relative paths (one per line)", text: $exclusions, axis: .vertical)
                    .lineLimit(1...3)
                    .focused($input, equals: .exclusions)
                Button("Review Folder", action: load)
            }
            if loading {
                ProgressView("Reviewing folder…")
            } else if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if let report {
                purpose(report)
                HStack {
                    TextField("Try “Keep drafts under each customer”", text: $refinement)
                        .focused($input, equals: .refinement)
                        .onSubmit(refine)
                    Button("Refine", action: refine).disabled(refinement.isEmpty)
                }
                if let refinementError { Text(refinementError).foregroundStyle(.secondary) }
                Text(summary(report)).foregroundStyle(.secondary)
                HSplitView {
                    CleaningTree(title: "Original", showProposal: false, entries: report.entries, keptInPlace: keptInPlace, selected: $selected)
                    CleaningTree(title: "Proposed", showProposal: true, entries: report.entries, keptInPlace: keptInPlace, selected: $selected)
                }
                if let entry = selectedEntry {
                    if entry.proposed != nil {
                        Toggle("Keep selected file in place", isOn: keepBinding(for: entry))
                    }
                    if previewOpen { preview(entry) }
                }
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button(previewOpen ? "Hide Preview" : "Preview") { previewOpen.toggle() }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(selectedEntry == nil || input != nil)
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(16)
        .frame(width: 830, height: 610)
        .onAppear(perform: load)
        .onChange(of: exclusions) { _ in
            worker.cancel()
            loading = false
            report = nil
            selected = nil
            error = nil
        }
        .onDisappear { worker.cancel() }
        .sheet(isPresented: $editingPurpose, onDismiss: load) {
            if let folder = request.folder, let suggested = report?.suggestedPurpose {
                PurposeSheet(folder: folder, suggestedPurpose: suggested)
            }
        }
    }

    @ViewBuilder
    private func purpose(_ report: CleaningReport) -> some View {
        if let saved = report.savedPurpose {
            Text("Saved purpose: \(saved.purpose)").lineLimit(2).textSelection(.enabled)
            Text(saved.source).font(.caption).lineLimit(1).textSelection(.enabled)
        } else if let suggested = report.suggestedPurpose {
            HStack(alignment: .firstTextBaseline) {
                Text("Suggested purpose: \(suggested)").textSelection(.enabled)
                Spacer()
                Button("Review and Remember…") { editingPurpose = true }
                    .disabled(request.folder == nil || report.purposeError != nil)
            }
            let names = report.purposeEvidence.map { $0.joined(separator: "/") }.joined(separator: ", ")
            Text("Filename evidence: \(names)").font(.caption).lineLimit(2).textSelection(.enabled)
        }
        if let error = report.purposeError {
            Text("Saved purpose unavailable. \(error)").foregroundStyle(.secondary)
        }
    }

    private func summary(_ report: CleaningReport) -> String {
        let proposals = report.entries.count { $0.proposed != nil }
        let kept = report.entries.count { $0.proposed != nil && keptInPlace.contains($0.pathBytes) }
        let unresolved = report.entries.count { [.missing, .uncertain, .unavailable].contains($0.status) }
        let skipped = report.entries.count { [.excluded, .unchecked].contains($0.status) }
        let drafts = draftsWithCustomers ? "Drafts under each customer." : "Drafts grouped together."
        let limit = report.limited ? " Scan limit reached. Some paths remained unchecked." : ""
        return "\(proposals - kept) proposed locations · \(kept) kept in place · \(unresolved) unresolved · \(skipped) skipped. \(drafts)\(limit)"
    }

    private func preview(_ entry: CleaningReport.Entry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.status.label).font(.headline)
            Text(entry.path.joined(separator: "/")).textSelection(.enabled)
            if let size = entry.size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            if let proposed = entry.proposed {
                Text(keptInPlace.contains(entry.pathBytes) ? "Kept in its original location." : "Proposed location: \(proposed.joined(separator: "/"))")
                    .textSelection(.enabled)
            }
            Text(entry.reason).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func keepBinding(for entry: CleaningReport.Entry) -> Binding<Bool> {
        Binding(get: { keptInPlace.contains(entry.pathBytes) }, set: { keep in
            if keep { keptInPlace.insert(entry.pathBytes) }
            else { keptInPlace.remove(entry.pathBytes) }
        })
    }

    private func refine() {
        let instruction = refinement.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        switch instruction {
        case "keep drafts under each customer":
            draftsWithCustomers = true
        case "group drafts together":
            draftsWithCustomers = false
        default:
            refinementError = "Try “Keep drafts under each customer” or “Group drafts together”."
            return
        }
        refinement = ""
        load()
    }

    private func load() {
        loading = true
        report = nil
        error = nil
        refinementError = nil
        selected = nil
        previewOpen = false
        input = nil
        let manager = FileManager.default
        let executable = ProcessInfo.processInfo.environment["PAIRFINDER_CLEANING"]
            ?? URL(fileURLWithPath: manager.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-cleaning").path
        var arguments = [request.root]
        if let base = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            arguments += [Data("--purpose-storage".utf8), Data(base.appendingPathComponent("PairFinder").path.utf8)]
        }
        for path in exclusions.split(whereSeparator: \.isNewline) {
            arguments += [Data("--exclude".utf8), Data(path.utf8)]
        }
        if draftsWithCustomers { arguments.append(Data("--drafts-with-customers".utf8)) }
        worker.submit(executable: executable, arguments: arguments) { result in
            loading = false
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                report = try decoder.decode(CleaningReport.self, from: result.get())
                onReview()
            } catch {
                self.error = "Unable to review this folder. \(error.localizedDescription)"
            }
        }
    }
}

private struct CleaningTree: View {
    private struct Row: Identifiable {
        // Use the exact UTF-8 representation for stable filenames.
        let id: Data
        let name: String
        let directory: Bool
        let entry: Int?
    }

    let title: String
    let showProposal: Bool
    let entries: [CleaningReport.Entry]
    let keptInPlace: Set<[Data]>
    @Binding var selected: Int?
    @State private var folder: [String] = []

    private var rows: [Row] {
        var result: [Data: Row] = [:]
        for (index, entry) in entries.enumerated() {
            let path = showProposal && !keptInPlace.contains(entry.pathBytes) ? entry.proposed ?? entry.path : entry.path
            guard path.count > folder.count,
                  zip(path, folder).allSatisfy({ $0.utf8.elementsEqual($1.utf8) }) else { continue }
            let name = path[folder.count]
            let key = Data(name.utf8)
            if path.count == folder.count + 1 {
                result[key] = Row(id: key, name: name, directory: entry.directory, entry: index)
            } else if result[key] == nil {
                result[key] = Row(id: key, name: name, directory: true, entry: nil)
            }
        }
        return result.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            HStack {
                Button {
                    folder.removeLast()
                    selected = nil
                } label: {
                    Label("Parent folder", systemImage: "chevron.up")
                }
                .labelStyle(.iconOnly)
                .disabled(folder.isEmpty)
                Text(folder.isEmpty ? "Review folder" : folder.joined(separator: "/"))
                    .lineLimit(1).truncationMode(.middle)
            }
            List(rows, selection: $selected) { row in
                HStack {
                    Image(systemName: row.directory ? "folder" : "doc")
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: row.name)
                        if let index = row.entry {
                            let entry = entries[index]
                            if entry.status != .folder {
                                let kept = entry.proposed != nil && keptInPlace.contains(entry.pathBytes)
                                Text(kept ? "Keep in place" : entry.status.label).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Spacer(minLength: 4)
                    if row.directory {
                        Button {
                            folder.append(row.name)
                            selected = nil
                        } label: {
                            Label("Open \(row.name)", systemImage: "chevron.right")
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                }
                .tag(row.entry ?? -1)
                .accessibilityElement(children: .contain)
            }
            .accessibilityLabel("\(title) tree")
        }
        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
