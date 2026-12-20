import Foundation
import PaneNavigation
import SwiftUI

struct CleaningPlan: Decodable {
    struct Move: Decodable, Identifiable {
        let id: Int
        let source: [String]
        let destination: [String]
        let creates: [[String]]
    }

    let moves: [Move]
    let unavailable: String?
    let rootDisplay: String
    let skipped: [ExcludedMove]

    struct ExcludedMove: Decodable {
        let source: [String]
        let reason: String
    }
}

struct CleaningApproval: Identifiable {
    let id: UUID
    let root: String
    let moves: [CleaningPlan.Move]
}

struct CleaningPlanSheet: View {
    let review: CleaningApproval
    let apply: ([Int]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<Int>

    init(review: CleaningApproval, apply: @escaping ([Int]) -> Void) {
        self.review = review
        self.apply = apply
        _selected = State(initialValue: Set(review.moves.prefix(100).map(\.id)))
    }

    private var folders: [[String]] {
        var seen = Set<[Data]>()
        return review.moves.filter { selected.contains($0.id) }.flatMap(\.creates).filter {
            seen.insert($0.map { Data($0.utf8) }).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Approve Spring Cleaning Changes").font(.headline)
            Text(verbatim: review.root).textSelection(.enabled)
            List {
                Section("Move files") {
                    ForEach(review.moves) { move in
                        Toggle(isOn: Binding(
                            get: { selected.contains(move.id) },
                            set: { enabled in
                                if enabled { selected.insert(move.id) }
                                else { selected.remove(move.id) }
                            }
                        )) {
                            VStack(alignment: .leading) {
                                Text(verbatim: move.source.joined(separator: "/"))
                                Text("To \(move.destination.joined(separator: "/"))")
                                    .foregroundStyle(.secondary)
                            }.textSelection(.enabled)
                        }
                    }
                }
                if !folders.isEmpty {
                    Section("Create required folders") {
                        ForEach(Array(folders.enumerated()), id: \.offset) { item in
                            Text(verbatim: item.element.joined(separator: "/")).textSelection(.enabled)
                        }
                    }
                }
            }
            if review.moves.count > 100 {
                Text("Select up to 100 moves per batch.").foregroundStyle(.secondary)
            }
            Text("PairFinder skips changed paths and occupied destinations. Inspect or undo this batch in Spring Cleaning History.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply \(selected.count) Selected Moves") {
                    apply(selected.sorted())
                    dismiss()
                }
                .disabled(selected.isEmpty || selected.count > 100)
            }
        }
        .padding()
        .frame(width: 650, height: 510)
    }
}

enum CleaningCommands {
    static var executable: String {
        ProcessInfo.processInfo.environment["PAIRFINDER_CLEANING"]
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("target/debug/pairfinder-cleaning").path
    }

    static var journal: String? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PairFinder Spring Cleaning", isDirectory: true).path
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(type, from: data)
    }
}

struct CleaningBatch: Decodable, Identifiable {
    struct Step: Decodable {
        struct Action: Decodable {
            struct Creation: Decodable { let path: [String] }
            struct Move: Decodable {
                let source: [String]
                let destination: [String]
            }

            let create: Creation?
            let move: Move?
        }

        enum Status: String, Decodable {
            case pending, applying, completed, skipped, undoing, undone

            var label: String {
                switch self {
                case .pending: return "Unattempted"
                case .applying: return "Interrupted or uncertain. Inspect this path."
                case .completed: return "Completed"
                case .skipped: return "Skipped"
                case .undoing: return "Undo interrupted or uncertain. Inspect this path."
                case .undone: return "Undone"
                }
            }
        }

        let action: Action
        let status: Status
        let message: String?

        var description: String {
            if let create = action.create { return "Create \(create.path.joined(separator: "/"))" }
            if let move = action.move {
                return "Move \(move.source.joined(separator: "/")) to \(move.destination.joined(separator: "/"))"
            }
            return "Change"
        }
    }

    let id: String
    let rootDisplay: String
    let steps: [Step]

    var summary: String {
        let done = steps.filter { $0.status == .completed }.count
        let undone = steps.filter { $0.status == .undone }.count
        let skipped = steps.filter { $0.status == .skipped }.count
        return "\(done) completed · \(undone) undone · \(skipped) skipped · \(steps.count - done - undone - skipped) uncertain or unattempted"
    }
}

struct CleaningHistorySheet: View {
    var onChange: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var batches: [CleaningBatch] = []
    @State private var selected: String?
    @State private var error: String?
    @State private var busy = false
    @State private var undoConfirmation = false

    private var batch: CleaningBatch? { batches.first { $0.id == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Spring Cleaning History").font(.headline)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if batches.isEmpty && !busy && error == nil { Text("No approved batches yet.") }
            HSplitView {
                List(batches, selection: $selected) { batch in
                    VStack(alignment: .leading) {
                        Text(verbatim: batch.rootDisplay).lineLimit(2)
                        Text(batch.summary).font(.caption).foregroundStyle(.secondary)
                        if let nanos = batch.id.split(separator: "-").first.flatMap({ Double($0) }) {
                            Text(Date(timeIntervalSince1970: nanos / 1_000_000_000), style: .time)
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }.tag(batch.id)
                }.frame(minWidth: 230)
                List {
                    if let batch {
                        ForEach(Array(batch.steps.enumerated()), id: \.offset) { entry in
                            VStack(alignment: .leading) {
                                Text(entry.element.description)
                                Text(entry.element.status.label).foregroundStyle(.secondary)
                                if let message = entry.element.message {
                                    Text(message).foregroundStyle(.secondary)
                                }
                            }.textSelection(.enabled)
                        }
                    }
                }.frame(minWidth: 370)
            }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Button("Refresh") { load() }.disabled(busy)
                Spacer()
                Button("Close") { dismiss() }.disabled(busy)
                Button("Undo Completed Steps…") { undoConfirmation = true }
                    .disabled(busy || batch?.steps.contains(where: {
                        $0.status == .completed || $0.status == .applying
                    }) != true)
            }
        }
        .padding()
        .frame(width: 780, height: 510)
        .interactiveDismissDisabled(busy)
        .onAppear { load() }
        .onDisappear { worker.cancel() }
        .confirmationDialog("Undo completed steps in this batch?", isPresented: $undoConfirmation) {
            if let id = selected {
                Button("Undo Completed Steps") { load(undo: id) }
            }
        } message: {
            Text("PairFinder keeps later edits and leaves uncertain steps for inspection.")
        }
    }

    private func load(undo id: String? = nil) {
        guard let journal = CleaningCommands.journal else {
            error = "The application support folder is unavailable."
            return
        }
        busy = true
        error = nil
        let args = id.map { ["--undo", journal, $0] } ?? ["--history", journal]
        worker.submit(executable: CleaningCommands.executable, arguments: args.map { Data($0.utf8) }) { result in
            busy = false
            do {
                let data = try result.get()
                if id != nil {
                    let updated = try CleaningCommands.decode(CleaningBatch.self, from: data)
                    if let index = batches.firstIndex(where: { $0.id == updated.id }) {
                        batches[index] = updated
                    }
                    onChange()
                } else {
                    batches = try CleaningCommands.decode([CleaningBatch].self, from: data)
                    if selected == nil { selected = batches.first?.id }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
