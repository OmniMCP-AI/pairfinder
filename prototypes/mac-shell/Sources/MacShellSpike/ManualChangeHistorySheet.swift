import Foundation
import PaneNavigation
import SwiftUI

private struct ManualChange: Decodable, Identifiable {
    let id: String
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

struct ManualChangeHistorySheet: View {
    let recoveryRoot: Data?
    let onFileChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var items: [ManualChange]?
    @State private var running = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Manual Change History").font(.headline)
            if let items, items.isEmpty {
                Text("No recorded changes.").foregroundStyle(.secondary)
            } else if let items {
                List(items) { item in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.destination ?? item.id)
                            if let source = item.source {
                                Text("\(item.sourceLabel) \(source)")
                                    .foregroundStyle(.secondary)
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
                        }
                        .textSelection(.enabled)
                        Spacer()
                        if item.status == "ready" {
                            Button("Undo") { undo(item) }
                                .buttonStyle(.borderless)
                                .disabled(running)
                        }
                    }
                }
            }
            if running { ProgressView() }
            if let message { Text(message).textSelection(.enabled) }
            HStack {
                Button("Refresh") { load() }.disabled(running)
                Spacer()
                Button("Close") { dismiss() }.disabled(running)
            }
        }
        .padding(16)
        .frame(minWidth: 570, minHeight: 320)
        .interactiveDismissDisabled(running)
        .onAppear { load() }
    }

    private func load() {
        submit([Data("history".utf8)]) { result in
            do {
                let decoder = JSONDecoder()
                decoder.keyDecodingStrategy = .convertFromSnakeCase
                items = try decoder.decode([ManualChange].self, from: result.get())
            } catch {
                items = nil
                message = error.localizedDescription
            }
        }
    }

    private func undo(_ item: ManualChange) {
        var arguments = [Data("undo".utf8), Data(item.id.utf8)]
        if item.undoUsesRecovery && !item.replacedFile {
            guard let recoveryRoot else {
                message = "Choose a private folder on the same volume in Recovery, then reopen Manual Change History."
                return
            }
            arguments.append(recoveryRoot)
        }
        submit(arguments) { result in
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

    private func submit(_ arguments: [Data], completion: @escaping (Result<Data, Error>) -> Void) {
        running = true
        do {
            try FileOperations.submit(worker: worker, arguments: arguments) { result in
                running = false
                completion(result)
            }
        } catch {
            running = false
            message = error.localizedDescription
        }
    }
}
