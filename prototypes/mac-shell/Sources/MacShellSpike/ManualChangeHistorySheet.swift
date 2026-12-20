import Foundation
import PaneNavigation
import SwiftUI

private struct ManualChange: Decodable, Identifiable {
    let id: String
    let source: String?
    let destination: String?
    let status: String
    let error: String?

    var detail: String? {
        switch status {
        case "moving", "undoing": "Interrupted. Check both locations before making another change."
        case "undone": "Undone"
        case "damaged": error ?? "Damaged record"
        default: nil
        }
    }
}

struct ManualChangeHistorySheet: View {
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
                Text("No recorded moves or renames.").foregroundStyle(.secondary)
            } else if let items {
                List(items) { item in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.destination ?? item.id)
                            if let source = item.source {
                                Text("From \(source)").foregroundStyle(.secondary)
                            }
                            if let detail = item.detail {
                                Text(detail).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .textSelection(.enabled)
                        Spacer()
                        if item.status == "ready" {
                            Button("Undo") { undo(item.id) }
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
        submit(["history"]) { result in
            do {
                items = try JSONDecoder().decode([ManualChange].self, from: result.get())
            } catch {
                items = nil
                message = error.localizedDescription
            }
        }
    }

    private func undo(_ id: String) {
        submit(["undo", id]) { result in
            do {
                _ = try result.get()
                message = "Original location restored."
            } catch {
                message = error.localizedDescription
            }
            onFileChange()
            load()
        }
    }

    private func submit(_ arguments: [String], completion: @escaping (Result<Data, Error>) -> Void) {
        running = true
        do {
            try FileOperations.submit(worker: worker, arguments: arguments.map { Data($0.utf8) }) { result in
                running = false
                completion(result)
            }
        } catch {
            running = false
            message = error.localizedDescription
        }
    }
}
