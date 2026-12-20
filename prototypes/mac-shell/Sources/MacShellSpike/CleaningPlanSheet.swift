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

    struct Tag: Decodable, Identifiable {
        let id: Int
        let source: [String]
        let name: String
        let existing: [String]
    }

    let moves: [Move]
    let tags: [Tag]?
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
    let tags: [CleaningPlan.Tag]
    let editMoveID: Int?
}

struct CleaningSelection: Encodable {
    let selected: [Int]
    var destinations: [[String]]? = nil
    var reviewID: String? = nil

    enum CodingKeys: String, CodingKey {
        case selected, destinations
        case reviewID = "review_id"
    }
}

struct CleaningDestinationPreview: Decodable {
    let id: String
    let proposedMoves: [CleaningPlan.Move]

    var selection: CleaningSelection {
        CleaningSelection(selected: proposedMoves.map(\.id), destinations: proposedMoves.map(\.destination), reviewID: id)
    }
}

struct CleaningDestinationRequest: Encodable {
    struct Move: Encodable {
        let id: Int
        let destination: [String]
    }

    let moves: [Move]

    func message() throws -> Data {
        var data = try JSONEncoder().encode(self)
        data.append(10)
        return data
    }
}

struct CleaningPlanSheet: View {
    let review: CleaningApproval
    @Binding var destinationPreview: CleaningDestinationPreview?
    @Binding var checkingDestinations: Bool
    let reviewDestinations: ([CleaningDestinationRequest.Move]) -> Void
    let apply: (CleaningSelection) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<Int>
    @State private var editingDestinations: Bool
    @State private var editedFolders: [Int: String] = [:]
    @State private var editedNames: [Int: String] = [:]

    init(
        review: CleaningApproval, destinationPreview: Binding<CleaningDestinationPreview?>, checkingDestinations: Binding<Bool>,
        reviewDestinations: @escaping ([CleaningDestinationRequest.Move]) -> Void, apply: @escaping (CleaningSelection) -> Void
    ) {
        self.review = review
        _destinationPreview = destinationPreview
        _checkingDestinations = checkingDestinations
        self.reviewDestinations = reviewDestinations
        self.apply = apply
        _selected = State(initialValue: Set(review.editMoveID.map { [$0] } ?? review.moves.prefix(100).map(\.id)))
        _editingDestinations = State(initialValue: review.editMoveID != nil)
    }

    private var selectedMoves: [CleaningPlan.Move] {
        review.moves.filter { selected.contains($0.id) }
    }

    private var revisedMoves: [CleaningDestinationRequest.Move] {
        selectedMoves.map { move in
            let folder = editedFolders[move.id].map { $0.isEmpty ? [] : $0.components(separatedBy: "/") }
                ?? Array(move.destination.dropLast())
            let filename = editedNames[move.id] ?? move.destination.last ?? ""
            return .init(id: move.id, destination: folder + [filename])
        }
    }

    private var canReviewDestinations: Bool {
        let moves = revisedMoves
        return moves.allSatisfy { !$0.destination.contains("") }
            && zip(selectedMoves, moves).contains { !samePath($0.destination, $1.destination) }
    }

    private var folders: [[String]] {
        var seen = Set<[Data]>()
        let moves = destinationPreview?.proposedMoves ?? selectedMoves
        return moves.flatMap(\.creates).filter {
            seen.insert($0.map { Data($0.utf8) }).inserted
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Approve Spring Cleaning Changes").font(.headline)
            Text(verbatim: review.root).textSelection(.enabled)
            List {
                if let destinationPreview {
                    Section("Reviewed moves") {
                        ForEach(destinationPreview.proposedMoves) { move in
                            paths(for: move, absoluteDestination: true)
                        }
                    }
                } else if editingDestinations {
                    Section("Edit destinations") {
                        Text("Enter folders relative to the review folder, using / between names. Leave the folder blank to move a file to the review folder itself.")
                            .foregroundStyle(.secondary)
                        ForEach(selectedMoves) { move in
                            let source = move.source.joined(separator: "/")
                            VStack(alignment: .leading) {
                                Text(verbatim: source).textSelection(.enabled)
                                TextField("Destination folder", text: Binding(
                                    get: { editedFolders[move.id] ?? move.destination.dropLast().joined(separator: "/") },
                                    set: { editedFolders[move.id] = $0 }
                                )).accessibilityLabel("Destination folder for \(source)")
                                TextField("Destination filename", text: Binding(
                                    get: { editedNames[move.id] ?? move.destination.last ?? "" },
                                    set: { editedNames[move.id] = $0 }
                                )).accessibilityLabel("Destination filename for \(source)")
                            }.disabled(checkingDestinations)
                        }
                    }
                } else {
                    if !review.moves.isEmpty {
                        Section("Move files") {
                            ForEach(review.moves) { move in
                                Toggle(isOn: selection(for: move.id, excluding: review.tags.filter {
                                    samePath($0.source, move.source)
                                }.map(\.id))) { paths(for: move) }
                            }
                        }
                    }
                    if !review.tags.isEmpty {
                        Section("Add Finder Tags") {
                            ForEach(review.tags) { tag in
                                Toggle(isOn: selection(for: tag.id, excluding: review.moves.filter {
                                    samePath($0.source, tag.source)
                                }.map(\.id))) {
                                    VStack(alignment: .leading) {
                                        Text(verbatim: tag.source.joined(separator: "/"))
                                        Text("Add “\(tag.name)”")
                                        if !tag.existing.isEmpty {
                                            Text("Current tags: \(tag.existing.joined(separator: ", "))")
                                                .foregroundStyle(.secondary)
                                        }
                                    }.textSelection(.enabled)
                                }
                            }
                        }
                    }
                }
                if (!editingDestinations || destinationPreview != nil) && !folders.isEmpty {
                    Section("Create required folders") {
                        ForEach(Array(folders.enumerated()), id: \.offset) { item in
                            Text(verbatim: item.element.joined(separator: "/")).textSelection(.enabled)
                        }
                    }
                }
            }
            if destinationPreview == nil, !editingDestinations {
                if !review.tags.isEmpty && !review.moves.isEmpty {
                    Text("Selecting a tag keeps that file in place for this batch.").foregroundStyle(.secondary)
                }
                if review.moves.count + review.tags.count > 100 {
                    Text("Select up to 100 changes per batch.").foregroundStyle(.secondary)
                }
            }
            Text("PairFinder skips changed paths and occupied destinations. Inspect or undo this batch in Spring Cleaning History.")
                .foregroundStyle(.secondary)
            HStack {
                if destinationPreview == nil, !editingDestinations {
                    Button("Clear Selection") { selected.removeAll() }.disabled(selected.isEmpty)
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                if let destinationPreview {
                    let count = destinationPreview.proposedMoves.count
                    Button(count == 1 ? "Apply Reviewed Move" : "Apply \(count) Reviewed Moves") {
                        apply(destinationPreview.selection)
                        dismiss()
                    }.disabled(count == 0)
                } else if editingDestinations {
                    Button("Back") {
                        editedFolders.removeAll()
                        editedNames.removeAll()
                        editingDestinations = false
                    }.disabled(checkingDestinations)
                    Button(checkingDestinations ? "Checking Destinations…" : "Review Destinations") {
                        reviewDestinations(revisedMoves)
                    }
                    .disabled(checkingDestinations || !canReviewDestinations)
                } else {
                    if !review.moves.isEmpty {
                        Button("Edit Selected Destinations…") { editingDestinations = true }
                            .disabled(selected.isEmpty || selected.count > 100 || selectedMoves.count != selected.count)
                            .help("Select moves to edit their destination folders and filenames.")
                    }
                    Button("Apply \(selected.count) Selected Changes") {
                        apply(CleaningSelection(selected: selected.sorted()))
                        dismiss()
                    }
                    .disabled(selected.isEmpty || selected.count > 100)
                }
            }
        }
        .padding()
        .frame(width: 650, height: 510)
    }

    private func samePath(_ first: [String], _ second: [String]) -> Bool {
        first.map { Data($0.utf8) } == second.map { Data($0.utf8) }
    }

    private func selection(for id: Int, excluding conflicts: [Int]) -> Binding<Bool> {
        Binding(get: { selected.contains(id) }, set: { enabled in
            if enabled {
                selected.subtract(conflicts)
                selected.insert(id)
            } else {
                selected.remove(id)
            }
        })
    }

    private func paths(for move: CleaningPlan.Move, absoluteDestination: Bool = false) -> some View {
        let destination = move.destination.joined(separator: "/")
        return VStack(alignment: .leading) {
            Text(verbatim: move.source.joined(separator: "/"))
            Text("To \(absoluteDestination ? review.root + "/" + destination : destination)")
                .foregroundStyle(.secondary)
        }.textSelection(.enabled)
    }
}

enum CleaningCommands {
    static var builtInExecutable: String { AdapterLocator.executable("pairfinder-cleaning") }

    static var executable: String {
        AdapterLocator.executable("pairfinder-cleaning", override: "PAIRFINDER_CLEANING")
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
            struct Tag: Decodable {
                let source: [String]
                let name: String
            }

            let create: Creation?
            let move: Move?
            let tag: Tag?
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
        let restoreConflict: Bool?
        let restorePath: [String]?

        var description: String {
            if let create = action.create { return "Create \(create.path.joined(separator: "/"))" }
            if let move = action.move {
                return "Move \(move.source.joined(separator: "/")) to \(move.destination.joined(separator: "/"))"
            }
            if let tag = action.tag {
                return "Add Finder tag “\(tag.name)” to \(tag.source.joined(separator: "/"))"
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
    private struct AlternateRestore: Identifiable {
        let batch: CleaningBatch
        let index: Int
        let move: CleaningBatch.Step.Action.Move

        var id: Int { index }
    }

    var onChange: () -> Void = {}
    @Environment(\.dismiss) private var dismiss
    @State private var worker = ListingWorker()
    @State private var batches: [CleaningBatch] = []
    @State private var selected: String?
    @State private var error: String?
    @State private var busy = false
    @State private var undoConfirmation = false
    @State private var alternateRestore: AlternateRestore?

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
                                if let path = entry.element.restorePath?.joined(separator: "/") {
                                    Text(entry.element.status == .undone ? "Restored as \(path)" : "Attempted restore to \(path)")
                                        .foregroundStyle(.secondary)
                                }
                                if entry.element.status == .completed, entry.element.restoreConflict == true,
                                   let move = entry.element.action.move {
                                    Button("Restore with a Different Name…") {
                                        alternateRestore = AlternateRestore(batch: batch, index: entry.offset, move: move)
                                    }.buttonStyle(.borderless).disabled(busy)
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
                Button("Undo Completed Steps") { load("--undo", arguments: [id]) }
            }
        } message: {
            Text("PairFinder keeps later edits and leaves uncertain steps for inspection.")
        }
        .sheet(item: $alternateRestore) { review in
            CleaningAlternateRestoreSheet(root: review.batch.rootDisplay, move: review.move) { filename in
                alternateRestore = nil
                load("--restore-as", arguments: [review.batch.id, String(review.index), filename])
            }
        }
    }

    private func load(_ operation: String = "--history", arguments: [String] = []) {
        guard let journal = CleaningCommands.journal else {
            error = "The application support folder is unavailable."
            return
        }
        busy = true
        error = nil
        let args = [operation, journal] + arguments
        worker.submit(executable: CleaningCommands.executable, arguments: args.map { Data($0.utf8) }) { result in
            busy = false
            do {
                let data = try result.get()
                if operation != "--history" {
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

private struct CleaningAlternateRestoreSheet: View {
    let root: String
    let move: CleaningBatch.Step.Action.Move
    let restore: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var filename = ""

    private var validName: Bool {
        !filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            filename != move.source.last && !filename.hasPrefix(".") && filename.utf8.count <= 255 &&
            !filename.contains(where: { "/\\:".contains($0) }) &&
            filename.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Restore with a Different Name").font(.headline)
            Text("The original path is occupied. Choose an unused name in the original folder to keep both files.")
            LabeledContent("Current path") {
                Text(verbatim: ([root] + move.destination).joined(separator: "/")).textSelection(.enabled)
            }
            TextField("New filename", text: $filename)
            LabeledContent("Restore to") {
                Text(verbatim: ([root] + move.source.dropLast() + [filename]).joined(separator: "/"))
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Restore File") { restore(filename) }.disabled(!validName)
            }
        }
        .padding()
        .frame(width: 560)
    }
}
