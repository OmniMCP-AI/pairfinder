import AppKit
import PaneNavigation
import SwiftUI

struct FinderTagSelection: Identifiable {
    struct Target: Identifiable, Sendable {
        let id: ListingRow.ID
        let name: String
        let file: URL
    }

    let id = UUID()
    let targets: [Target]
}

struct FinderTagUndo {
    let title: String
    let changes: [FinderTags.Change]
}

struct FinderTagSheet: View {
    private enum Action: String, CaseIterable {
        case add = "Add", remove = "Remove", recolor = "Change Color"

        func edit(color: FinderTagColor) -> FinderTags.Edit {
            switch self {
            case .add: return .add(color)
            case .remove: return .remove
            case .recolor: return .recolor(color)
            }
        }
    }

    private struct Row: Identifiable {
        let target: FinderTagSelection.Target
        var inspection: FinderTags.Inspection?
        var error: Error?
        var id: FinderTagSelection.Target.ID { target.id }

        func reloading() -> Self {
            var row = self
            do {
                row.inspection = try inspection.map(FinderTags.refresh) ?? FinderTags.inspect(target.file)
                row.error = nil
            } catch {
                row.error = error
            }
            return row
        }
    }

    private struct Outcome {
        var undo: FinderTagUndo?
        var status: String?
        var errors: [String] = []
    }

    let selection: FinderTagSelection
    @Binding var undo: FinderTagUndo?
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [Row] = []
    @State private var action: Action = .add
    @State private var name = ""
    @State private var color: FinderTagColor = .none
    @State private var running = false
    @State private var status: String?
    @State private var errors: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Finder Tags").font(.headline)
            List(rows) { row in
                VStack(alignment: .leading, spacing: 4) {
                    Text(row.target.name)
                    if let error = row.error {
                        Text(error.localizedDescription).foregroundStyle(.red)
                    } else if let tags = row.inspection?.tags {
                        if tags.isEmpty {
                            Text("No Finder tags").foregroundStyle(.secondary)
                        }
                        ForEach(Array(tags.enumerated()), id: \.offset) { _, tag in
                            Button {
                                name = tag.name
                                if let tagColor = tag.color { color = tagColor }
                            } label: {
                                HStack {
                                    if let tagColor = tag.color, tagColor != .none {
                                        Circle().fill(tagColor.swatch).frame(width: 8, height: 8)
                                    }
                                    Text("\(tag.name) (\(tag.color?.title ?? "Unknown Color"))")
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            .frame(minHeight: 150, idealHeight: 210)
            HStack {
                TextField("Tag name", text: $name)
                Picker("Action", selection: $action) {
                    ForEach(Action.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                if action != .remove {
                    Picker("Color", selection: $color) {
                        ForEach(FinderTagColor.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                }
                Button("Apply") { apply() }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || running)
            }
            if running { ProgressView() }
            if let status { Text(status) }
            if !errors.isEmpty {
                ScrollView {
                    Text(errors.joined(separator: "\n"))
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 100)
            }
            HStack {
                Button("Refresh") { refresh() }.disabled(running)
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(selection.targets.map(\.file))
                }
                if let undo {
                    Button("Undo Last Tag Edit") { undoEdit(undo) }
                        .help(undo.title)
                        .disabled(running)
                }
                Spacer()
                Button("Done") { dismiss() }.disabled(running)
            }
        }
        .padding(16)
        .frame(minWidth: 590)
        .interactiveDismissDisabled(running)
        .onAppear { refresh() }
    }

    private func refresh() {
        let previousUndo = undo
        run { Outcome(undo: previousUndo) }
    }

    private func apply() {
        let name = name
        let action = action
        let edit = action.edit(color: color)
        let rows = rows
        let previousUndo = undo
        run {
            var changed: [FinderTags.Change] = []
            var errors: [String] = []
            for row in rows {
                if let error = row.error {
                    errors.append("\(row.target.name) — \(error.localizedDescription)")
                    continue
                }
                guard let inspection = row.inspection else { continue }
                do {
                    if let change = try FinderTags.edit(edit, name: name, on: inspection) { changed.append(change) }
                } catch {
                    errors.append("\(row.target.name) — \(error.localizedDescription)")
                }
            }
            let note = "\(action.rawValue) “\(name)” on \(changed.count) item(s)"
            let record = changed.isEmpty ? previousUndo : FinderTagUndo(title: note, changes: changed)
            return Outcome(undo: record, status: "Updated \(changed.count) of \(rows.count) items.", errors: errors)
        }
    }

    private func undoEdit(_ record: FinderTagUndo) {
        run {
            var remaining: [FinderTags.Change] = []
            var errors: [String] = []
            var restored = 0
            var alreadyRestored = 0
            for change in record.changes {
                do {
                    if try FinderTags.undo(change) { restored += 1 } else { alreadyRestored += 1 }
                } catch {
                    remaining.append(change)
                    errors.append("\(change.file.lastPathComponent) — \(error.localizedDescription)")
                }
            }
            let note = "Restored \(restored) of \(record.changes.count) items."
                + (alreadyRestored == 0 ? "" : " Already restored on \(alreadyRestored).")
            let next = remaining.isEmpty ? nil : FinderTagUndo(title: record.title, changes: remaining)
            return Outcome(undo: next, status: note, errors: errors)
        }
    }

    private func run(_ operation: @escaping () -> Outcome) {
        running = true
        let previousRows = rows.isEmpty ? selection.targets.map { Row(target: $0) } : rows
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = operation()
            let loaded = previousRows.map { $0.reloading() }
            DispatchQueue.main.async {
                rows = loaded
                undo = outcome.undo
                status = outcome.status
                errors = outcome.errors
                running = false
            }
        }
    }
}

extension FinderTagColor {
    var title: String {
        switch self {
        case .none: return "No Color"
        case .gray: return "Gray"
        case .green: return "Green"
        case .purple: return "Purple"
        case .blue: return "Blue"
        case .yellow: return "Yellow"
        case .red: return "Red"
        case .orange: return "Orange"
        }
    }

    fileprivate var swatch: Color {
        switch self {
        case .none: return .clear
        case .gray: return .gray
        case .green: return .green
        case .purple: return .purple
        case .blue: return .blue
        case .yellow: return .yellow
        case .red: return .red
        case .orange: return .orange
        }
    }
}
