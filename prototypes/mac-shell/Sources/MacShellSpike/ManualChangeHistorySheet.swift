import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct ManualChange: Decodable, Identifiable {
    struct Batch: Decodable {
        let id: String
        let step: UInt64
    }

    let id: String
    let batch: Batch?
    let source: String?
    let destination: String?
    let recoveryRoot: String?
    let requiresRecovery: Bool?
    let replacement: Bool?
    let originalRecoveryId: String?
    let replacementRecoveryId: String?
    let status: String
    let error: String?

    var replacedFile: Bool { replacement == true }

    var undoUsesRecovery: Bool { requiresRecovery ?? (source == nil) }

    var needsRecoverySelection: Bool { undoUsesRecovery && !replacedFile }

    var sourceLabel: String {
        if replacedFile { return "Replaced with a copy from" }
        return undoUsesRecovery ? "Copied from" : "From"
    }

    var detail: String? {
        switch status {
        case "copying", "creating", "moving", "replacing", "undoing": "Interrupted. Check the listed paths before making another change."
        case "undone": "Undone"
        case "damaged": error ?? "Damaged record"
        default: nil
        }
    }
}

struct ManualChangeGroup: Identifiable {
    enum ID: Hashable { case batch(String), item(String) }

    let id: ID
    let items: [ManualChange]

    var undoable: [ManualChange] { items.filter { $0.status == "ready" } }

    static func group(_ items: [ManualChange]) -> [Self] {
        var order: [ID] = []
        var grouped: [ID: [ManualChange]] = [:]
        for item in items {
            let id: ID = item.batch.map { .batch($0.id) } ?? .item(item.id)
            if grouped[id] == nil { order.append(id) }
            grouped[id, default: []].append(item)
        }
        return order.compactMap { id in
            grouped[id].map { records in
                Self(id: id, items: records.sorted { ($0.batch?.step ?? 0) > ($1.batch?.step ?? 0) })
            }
        }
    }
}

struct ManualChangeHistorySheet: View {
    private struct BatchUndo {
        let items: [ManualChange]
        var attempted = 0
        var failed = 0
        var stopping = false
    }

    let recoveryRoot: Data?
    var verifiedRecoveryFolder: RecoveryFolderChoice? = nil
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var groups: [ManualChangeGroup]?
    @State private var running = false
    @State private var message: String?
    @State private var reviewedChanges: [ManualChange] = []
    @State private var confirmUndo = false
    @State private var batchUndo: BatchUndo?
    @State private var undoErrors: [String: String] = [:]
    @State private var chosenRecoveryRoot: Data?

    private var busy: Bool { running || batchUndo != nil }
    private var undoRecoveryRoot: Data? { chosenRecoveryRoot ?? verifiedRecoveryFolder?.path ?? recoveryRoot }

    private let chooseRecovery = "Choose a private Recovery folder on the same volume, then review the change again."

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Manual Change History").font(.headline)
            if let groups, groups.isEmpty {
                Text("No recorded changes.").foregroundStyle(.secondary)
            } else if let groups {
                List(groups) { group in
                    switch group.id {
                    case .batch:
                        Section {
                            ForEach(group.items, content: changeRow)
                        } header: {
                            HStack {
                                Text("Manual batch · \(group.items.count) recorded")
                                Spacer()
                                if !group.undoable.isEmpty {
                                    Button("Undo Batch…") { reviewUndo(group.undoable) }
                                        .buttonStyle(.borderless)
                                        .disabled(busy)
                                }
                            }
                        }
                    case .item:
                        ForEach(group.items, content: changeRow)
                    }
                }
            }
            if let batchUndo {
                ProgressView(value: Double(batchUndo.attempted), total: Double(batchUndo.items.count)) {
                    Text(batchUndo.stopping ? "Stopping after the current change…" :
                            "Undoing change \(min(batchUndo.attempted + 1, batchUndo.items.count)) of \(batchUndo.items.count)…")
                }
            } else if running {
                ProgressView()
            }
            if let message { Text(message).textSelection(.enabled) }
            if groups?.contains(where: { $0.undoable.contains(where: \.needsRecoverySelection) }) == true {
                HStack {
                    Button("Choose Recovery Folder…", action: chooseRecoveryFolder).disabled(busy)
                    if let undoRecoveryRoot {
                        Text(FileAction.display(undoRecoveryRoot)).textSelection(.enabled)
                    }
                }
            }
            HStack {
                Button("Refresh") { load() }.disabled(busy)
                Spacer()
                if let batchUndo {
                    Button("Stop After Current") { self.batchUndo?.stopping = true }
                        .disabled(batchUndo.stopping)
                } else {
                    Button("Close") { dismiss() }.disabled(busy)
                }
            }
        }
        .padding(16)
        .frame(minWidth: 570, minHeight: 320)
        .interactiveDismissDisabled(busy)
        .alert("Undo Batch?", isPresented: $confirmUndo) {
            Button("Cancel", role: .cancel) {}
            Button("Undo Batch") {
                message = nil
                batchUndo = BatchUndo(items: reviewedChanges)
                undoNext()
            }
        } message: {
            Text("Undo \(reviewedChanges.count) completed changes in reverse order. Review the outcome of each change in this batch.")
        }
        .onAppear { load() }
        .onDisappear { batchUndo?.stopping = true }
    }

    private func changeRow(_ item: ManualChange) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.destination ?? item.id)
                if let source = item.source {
                    Text("\(item.sourceLabel) \(source)").foregroundStyle(.secondary)
                }
                if let recoveryRoot = item.recoveryRoot {
                    Text("Recovery folder \(recoveryRoot)").foregroundStyle(.secondary)
                }
                if let originalID = item.originalRecoveryId, item.status != "undone" {
                    Text("Original Recovery record \(originalID)").foregroundStyle(.secondary)
                }
                if let replacementID = item.replacementRecoveryId, item.status == "undoing" {
                    Text("Replacement Recovery record \(replacementID)").foregroundStyle(.secondary)
                }
                if let detail = item.detail {
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                if let error = undoErrors[item.id] {
                    Text(error).font(.caption).foregroundStyle(.secondary)
                }
            }
            .textSelection(.enabled)
            Spacer()
            if item.status == "ready" {
                Button("Undo") { undo(item) }
                    .buttonStyle(.borderless)
                    .disabled(busy)
            }
        }
    }

    private func load() {
        submit([Data("history".utf8)]) { result in
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                let items = try decoder.decode([ManualChange].self, from: result.get())
                groups = ManualChangeGroup.group(items)
            } catch {
                groups = nil
                message = error.localizedDescription
            }
        }
    }

    private func reviewUndo(_ items: [ManualChange]) {
        if undoRecoveryRoot == nil && items.contains(where: \.needsRecoverySelection) {
            message = chooseRecovery
            return
        }
        reviewedChanges = items
        confirmUndo = true
    }

    private func undoNext() {
        guard let batchUndo else { return }
        if batchUndo.stopping || batchUndo.attempted == batchUndo.items.count {
            let succeeded = batchUndo.attempted - batchUndo.failed
            let remaining = batchUndo.items.count - batchUndo.attempted
            let summary = "Undid \(succeeded) of \(batchUndo.items.count) changes."
            let failed = batchUndo.failed > 0 ? " \(batchUndo.failed) could not be undone." : ""
            let skipped = remaining > 0 ? " Stopped with \(remaining) remaining." : ""
            message = summary + failed + skipped
            self.batchUndo = nil
            onFileChange()
            load()
            return
        }

        let item = batchUndo.items[batchUndo.attempted]
        submitUndo(item) { result in
            self.batchUndo?.attempted += 1
            if case .failure(let error) = result {
                undoErrors[item.id] = error.localizedDescription
                self.batchUndo?.failed += 1
            }
            DispatchQueue.main.async { undoNext() }
        }
    }

    private func undo(_ item: ManualChange) {
        if item.needsRecoverySelection && undoRecoveryRoot == nil {
            message = chooseRecovery
            return
        }
        submitUndo(item) { result in
            do {
                _ = try result.get()
                message = item.replacedFile
                    ? "Original file restored. Replacement moved to Recovery."
                    : (item.undoUsesRecovery ? "Item moved to Recovery." : "Original location restored.")
            } catch {
                message = error.localizedDescription
            }
            onFileChange()
            load()
        }
    }

    private func submitUndo(_ item: ManualChange, completion: @escaping (Result<Data, Error>) -> Void) {
        var arguments = [Data("undo".utf8), Data(item.id.utf8)]
        undoErrors[item.id] = nil
        do {
            if item.needsRecoverySelection, let undoRecoveryRoot {
                let verifiedFolder = chosenRecoveryRoot == nil ? verifiedRecoveryFolder : nil
                arguments += try verifiedFolder?.adapterArguments() ?? [undoRecoveryRoot]
            }
            submit(arguments, completion: completion)
        } catch {
            completion(.failure(error))
        }
    }

    private func chooseRecoveryFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.message = "Choose an existing private folder on the same volume as the copies you want to undo."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosenRecoveryRoot = url.withUnsafeFileSystemRepresentation { pointer in
            pointer.map { Data(bytes: $0, count: strlen($0)) }
        }
        message = nil
    }

    private func submit(_ arguments: [Data], completion: @escaping (Result<Data, Error>) -> Void) {
        running = true
        do {
            try FileOperations.submit(worker: worker, arguments: arguments) { result in
                running = false
                completion(result)
            }
        } catch {
            running = false
            completion(.failure(error))
        }
    }
}
