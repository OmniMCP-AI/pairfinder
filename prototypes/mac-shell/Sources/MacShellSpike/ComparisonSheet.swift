import AppKit
import Foundation
import PaneNavigation
import SwiftUI

private enum CopyDirection: String, Codable, CaseIterable {
    case leftToRight = "left_to_right"
    case rightToLeft = "right_to_left"

    var label: String { self == .leftToRight ? "Left to right" : "Right to left" }
}

private struct ComparisonCopy: Decodable {
    let direction: CopyDirection
    let destination: String
    let evidence: String
}

private struct ComparisonCopyOutcome: Codable, Identifiable {
    var id: UUID?
    let status: String
    let destination: String
    let message: String?
    var undo: String?
    var recoveryID: String?

    var label: String {
        let description: String
        switch status {
        case "copied": description = "Copied"
        case "blocked": description = "Skipped"
        case "stopped": description = "Copy stopped"
        case "undone": description = "Moved to Recovery"
        case "undo_blocked": description = "Undo skipped"
        case "inspect": description = "Check destination"
        default: description = "Outcome unavailable"
        }
        return "\(description) — \(destination)"
            + (recoveryID.map { "\nRecovery ID \($0)" } ?? "")
            + (message.map { "\n\($0)" } ?? "")
    }
}

private struct SavedComparisonPair: Identifiable, Codable, Equatable {
    let id: UUID
    let left: Data
    let right: Data
    let direction: CopyDirection
    let recursive: Bool
    let verifyContents: Bool
    let tolerance: String
    let exclusions: String
    let scope: Data?
}

private struct SavedComparisonLocations: Decodable {
    struct Location: Decodable {
        let path: [UInt8]
    }

    let left: Location
    let right: Location
}

private struct ComparisonReport: Decodable {
    struct Entry: Decodable {
        let path: String
        let status: String
        let copy: ComparisonCopy?
        let copyIssue: String?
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
    let recoveryFolder: Data?
    let refresh: () -> Void
    @ObservedObject var imageOverlay: ImageOverlayModel
    var runOnAppear = false
    @Environment(\.dismiss) private var dismiss
    @AppStorage("savedComparisonPairs") private var savedPairData = Data()
    @AppStorage(Self.outcomeKey) private var outcomeData = Data()
    @State private var openedPair: SavedComparisonPair?
    @State private var direction = CopyDirection.leftToRight
    @State private var selected = Set<Int>()
    @State private var review: [ComparisonCopy]?
    @State private var applying = false
    @State private var copyProgress = 0
    @State private var showCopyResults = false
    @State private var pendingUndo: ComparisonCopyOutcome?
    @State private var undoRecoveryFolder: Data?
    @State private var confirmUndo = false
    @State private var visible = false
    @State private var recursive = false
    @State private var verifyContents = false
    @State private var tolerance = "0"
    @State private var exclusions = ""
    @State private var loading = false
    @State private var saving = false
    @State private var generation = 0
    @State private var report: ComparisonReport?
    @State private var error: String?
    @State private var worker = ListingWorker()
    @State private var overlayOpen = false

    private var currentLeft: Data { openedPair?.left ?? leftPath }
    private var currentRight: Data { openedPair?.right ?? rightPath }
    private var optionsLocked: Bool { loading || saving || openedPair != nil }
    private static let outcomeKey = "comparisonCopyOutcomes"

    private var outcomes: [ComparisonCopyOutcome] {
        (try? JSONDecoder().decode([ComparisonCopyOutcome].self, from: outcomeData)) ?? []
    }
    private var savedPairs: [SavedComparisonPair] {
        (try? JSONDecoder().decode([SavedComparisonPair].self, from: savedPairData)) ?? []
    }

    var body: some View {
        Group {
            if let review { approvalView(review) }
            else { comparisonView }
        }
        .padding(16)
        .frame(minWidth: 630, minHeight: 420)
        .interactiveDismissDisabled(applying)
        .sheet(isPresented: $overlayOpen) { ImageOverlaySheet(model: imageOverlay) }
        .onChange(of: recursive) { _ in invalidateReport() }
        .onChange(of: tolerance) { _ in invalidateReport() }
        .onChange(of: verifyContents) { _ in invalidateReport() }
        .onChange(of: exclusions) { _ in invalidateReport() }
        .onChange(of: direction) { _ in selected.removeAll() }
        .onAppear {
            visible = true
            if runOnAppear, report == nil { compare() }
        }
        .onDisappear {
            visible = false
            generation += 1
            if !applying { worker.cancel() }
        }
        .alert("Undo this copy?", isPresented: $confirmUndo) {
            Button("Cancel", role: .cancel) { pendingUndo = nil }
            Button("Choose Recovery Folder…") { chooseRecoveryFolder() }
            Button("Move Copy to Recovery") { undoCopy() }
        } message: {
            if let pendingUndo, let undoRecoveryFolder {
                Text("\(pendingUndo.destination)\n\nRecovery folder \(display(undoRecoveryFolder))")
            }
        }
    }

    private var comparisonView: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Compare folders").font(.headline)
            Text("Left: \(display(currentLeft))").lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Text("Right: \(display(currentRight))").lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            HStack {
                Toggle("Include subfolders", isOn: $recursive)
                    .disabled(optionsLocked)
                TextField("Tolerance (seconds)", text: $tolerance)
                    .frame(width: 160)
                    .accessibilityLabel("Timestamp tolerance in seconds")
                    .disabled(optionsLocked)
                Spacer()
                Button(openedPair == nil ? "Compare" : "Recheck", action: compare)
                    .disabled(loading || saving || applying || UInt64(tolerance) == nil
                              || (openedPair != nil && openedPair?.scope == nil))
            }
            HStack {
                Toggle("Verify file contents", isOn: $verifyContents).disabled(optionsLocked)
                Spacer()
                Picker("Copy direction", selection: $direction) {
                    ForEach(CopyDirection.allCases, id: \.self) { direction in
                        Text(direction.label).tag(direction)
                    }
                }
                .fixedSize()
                .disabled(optionsLocked)
            }
            DisclosureGroup("Exclusions") {
                Text("Enter one relative path per line.").foregroundStyle(.secondary)
                TextEditor(text: $exclusions)
                    .frame(height: 60)
                    .accessibilityLabel("Paths to exclude")
                    .disabled(optionsLocked)
            }
            Text(verifyContents
                ? "Reads matching regular files. Use folders and volumes you trust."
                : "Compares metadata. File contents remain unverified.")
                .foregroundStyle(.secondary)
            if loading { ProgressView("Comparing…") }
            if saving { ProgressView("Saving folder pair…") }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if showCopyResults {
                List(outcomes.reversed()) { outcome in
                    HStack {
                        Text(outcome.label).textSelection(.enabled)
                        Spacer()
                        if outcome.undo != nil {
                            Button("Undo…") { requestUndo(outcome) }.disabled(applying)
                        }
                    }
                }
            } else if let report {
                if openedPair != nil {
                    let count = report.entries.filter { $0.copy?.direction == direction }.count
                    Text("\(count) \(count == 1 ? "file eligible" : "files eligible") to copy. Select the files to review.")
                        .foregroundStyle(.secondary)
                }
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
                        comparisonRow(report.entries[index], index: index)
                    }
                }
            } else {
                Spacer()
            }
            HStack {
                Menu("Saved Pairs") {
                    ForEach(savedPairs) { pair in
                        Button("Recheck \(display(pair.left)) ↔ \(display(pair.right))") { openPair(pair) }
                    }
                    if let openedPair {
                        Divider()
                        Button("Remove Open Pair", role: .destructive) {
                            storePairs(savedPairs.filter { $0.id != openedPair.id })
                            self.openedPair = nil
                            invalidateReport()
                            error = nil
                        }
                    }
                }
                .disabled(savedPairs.isEmpty || loading || saving || applying)
                if openedPair?.scope == nil {
                    Button(openedPair == nil ? "Save Pair" : "Authorize Pair", action: savePair)
                        .disabled(loading || saving || applying || UInt64(tolerance) == nil)
                }
                Spacer()
                if !outcomes.isEmpty, !showCopyResults {
                    Button("Copy Results") {
                        selected.removeAll()
                        showCopyResults = true
                    }
                    .disabled(loading || saving)
                }

                if let (left, right) = imagePair, openedPair == nil {
                    Button("Image Overlay…") {
                        imageOverlay.load(left: left, right: right)
                        overlayOpen = true
                    }
                    .disabled(imageOverlay.loading || saving)
                }
                if let report, !selected.isEmpty {
                    Button("Review Copies…") {
                        review = selected.sorted().compactMap { report.entries[$0].copy }
                    }
                    .disabled(saving)
                }
                Button(loading || saving ? "Cancel" : "Close") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
            }
        }
    }

    private func comparisonRow(_ entry: ComparisonReport.Entry, index: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                if let copy = entry.copy, copy.direction == direction {
                    Toggle(isOn: Binding(
                        get: { selected.contains(index) },
                        set: { enabled in
                            if enabled { selected.insert(index) }
                            else { selected.remove(index) }
                        }
                    )) { Text(entry.path) }
                } else {
                    Text(entry.path)
                }
                Spacer()
                Text(entry.status).foregroundStyle(.secondary)
            }
            if let copy = entry.copy, copy.direction == direction {
                Text(copy.destination).foregroundStyle(.secondary).textSelection(.enabled)
            } else if ["Differs", "Newer on left", "Newer on right", "Unverified"].contains(entry.status) {
                let destination = display(direction == .leftToRight ? currentRight : currentLeft)
                Text("Destination occupied — \(destination.hasSuffix("/") ? destination : destination + "/")\(entry.path)")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else if let issue = entry.copyIssue,
                      entry.status == (direction == .leftToRight ? "Only on left" : "Only on right") {
                let destination = display(direction == .leftToRight ? currentRight : currentLeft)
                Text("\(destination.hasSuffix("/") ? destination : destination + "/")\(entry.path) — \(issue)")
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
    }

    private func approvalView(_ copies: [ComparisonCopy]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Approve \(copies.count) \(copies.count == 1 ? "copy" : "copies")").font(.headline)
            Text(direction.label).foregroundStyle(.secondary)
            Text("PairFinder rechecks each source and creates only new files at these destinations. Review the outcomes before retrying any skipped copy.")
            List(copies.indices, id: \.self) { index in
                Text(copies[index].destination).textSelection(.enabled)
            }
            if applying { ProgressView("Copying… \(copyProgress) of \(copies.count)") }
            HStack {
                Spacer()
                Button("Cancel") { review = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
                Button("Copy Files") { apply(copies) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(applying)
            }
        }
    }

    private var executable: String {
        AdapterLocator.executable("pairfinder-compare", override: "PAIRFINDER_COMPARE")
    }

    private func invalidateReport() {
        guard !loading else { return }
        report = nil
        selected.removeAll()
    }

    private func openPair(_ pair: SavedComparisonPair) {
        openedPair = pair
        direction = pair.direction
        recursive = pair.recursive
        verifyContents = pair.verifyContents
        tolerance = pair.tolerance
        exclusions = pair.exclusions
        guard pair.scope != nil else {
            invalidateReport()
            showCopyResults = false
            error = "Authorize these folders to save their identities before rechecking this pair."
            return
        }
        compare()
    }

    private func savePair() {
        let replacing = openedPair
        let arguments = [Data("--save-pair".utf8), currentLeft, currentRight, Data(direction.rawValue.utf8)]
        saving = true
        error = nil
        worker.submit(executable: executable, arguments: arguments) { result in
            saving = false
            do {
                let scope = try result.get()
                let locations = try JSONDecoder().decode(SavedComparisonLocations.self, from: scope)
                let left = Data(locations.left.path)
                let right = Data(locations.right.path)
                var pairs = savedPairs
                let index = pairs.firstIndex { $0.id == replacing?.id || ($0.left == left && $0.right == right) }
                let pair = SavedComparisonPair(
                    id: index.map { pairs[$0].id } ?? UUID(),
                    left: left, right: right, direction: direction,
                    recursive: recursive, verifyContents: verifyContents,
                    tolerance: tolerance, exclusions: exclusions, scope: scope
                )
                if let index { pairs[index] = pair }
                else { pairs.append(pair) }
                storePairs(pairs)
                if replacing != nil { openPair(pair) }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func storePairs(_ pairs: [SavedComparisonPair]) {
        do { savedPairData = try JSONEncoder().encode(pairs) }
        catch { self.error = error.localizedDescription }
    }

    private func apply(_ copies: [ComparisonCopy]) {
        guard !applying else { return }
        if let openedPair, !savedPairs.contains(openedPair) {
            review = nil
            invalidateReport()
            error = "This saved pair changed. Reopen the saved pair for a fresh review."
            return
        }
        do {
            let journal = try FileOperations.journalURL()
            var protections = [Data("--protect".utf8), Data(journal.path.utf8)]
            if let recoveryFolder {
                protections += [Data("--protect".utf8), recoveryFolder]
            }
            applying = true
            copyProgress = 0
            applyNext(copies, at: 0, protections: protections)
        } catch {
            self.error = error.localizedDescription
            review = nil
        }
    }

    private func applyNext(_ copies: [ComparisonCopy], at index: Int, protections: [Data]) {
        guard index < copies.count else {
            applying = false
            report = nil
            selected.removeAll()
            showCopyResults = true
            review = nil
            refresh()
            return
        }
        let item = copies[index]
        copyProgress = index
        let id = UUID()
        storeOutcomes([ComparisonCopyOutcome(
            id: id, status: "inspect", destination: item.destination,
            message: "Check the destination to confirm the copy outcome."
        )])
        var arguments = [Data("--copy".utf8), Data(item.evidence.utf8)]
        if let scope = openedPair?.scope { arguments += [Data("--pair".utf8), scope] }
        arguments += protections
        let stop: (ComparisonCopyOutcome) -> Void = { outcome in
            let skipped = copies.dropFirst(index + 1).map { remaining in
                ComparisonCopyOutcome(id: UUID(), status: "blocked", destination: remaining.destination,
                                      message: "Copy stopped before this file.")
            }
            storeOutcomes([outcome] + skipped)
            applyNext(copies, at: copies.count, protections: protections)
        }
        worker.submit(executable: executable, arguments: arguments) { result in
            do {
                var outcome = try JSONDecoder().decode(ComparisonCopyOutcome.self, from: result.get())
                outcome.id = id
                if outcome.status == "stopped" || (openedPair != nil && outcome.status == "inspect") {
                    stop(outcome)
                    return
                }
                storeOutcomes([outcome])
                applyNext(copies, at: index + 1, protections: protections)
            } catch {
                // The helper may have published the active item before it stopped.
                let interrupted = ComparisonCopyOutcome(
                    id: id, status: "inspect", destination: item.destination, message: error.localizedDescription
                )
                stop(interrupted)
            }
        }
    }

    private func storeOutcomes(_ changes: [ComparisonCopyOutcome]) {
        // Mutations run on the main queue. Read again so another window's results survive.
        let latest = UserDefaults.standard.data(forKey: Self.outcomeKey) ?? Data()
        var records = (try? JSONDecoder().decode([ComparisonCopyOutcome].self, from: latest)) ?? []
        for change in changes {
            if let index = records.firstIndex(where: { $0.id == change.id }) { records[index] = change }
            else { records.append(change) }
        }
        do { outcomeData = try JSONEncoder().encode(records) }
        catch { self.error = error.localizedDescription }
    }

    private func requestUndo(_ outcome: ComparisonCopyOutcome) {
        pendingUndo = outcome
        undoRecoveryFolder = undoRecoveryFolder ?? recoveryFolder
        if undoRecoveryFolder == nil { chooseRecoveryFolder() }
        else { confirmUndo = true }
    }

    private func chooseRecoveryFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a private Recovery folder on the copy’s volume"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.begin { response in
            guard visible, response == .OK, let url = panel.url else {
                pendingUndo = nil
                return
            }
            undoRecoveryFolder = url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { Data(bytes: $0, count: strlen($0)) }
            }
            confirmUndo = undoRecoveryFolder != nil
        }
    }

    private func undoCopy() {
        guard let original = pendingUndo, let recoveryFolder = undoRecoveryFolder,
              let receipt = original.undo else { return }
        pendingUndo = nil
        do {
            let journal = try FileOperations.journalURL()
            let arguments = [Data("--undo-copy".utf8), Data(receipt.utf8), recoveryFolder,
                             Data("--protect".utf8), Data(journal.path.utf8)]
            applying = true
            storeOutcomes([ComparisonCopyOutcome(
                id: original.id, status: "inspect", destination: original.destination,
                message: "Check the destination and Recovery folder to confirm the undo outcome."
            )])
            worker.submit(executable: executable, arguments: arguments) { result in
                do {
                    var outcome = try JSONDecoder().decode(ComparisonCopyOutcome.self, from: result.get())
                    outcome.id = original.id
                    if outcome.status == "undo_blocked" { outcome.undo = receipt }
                    storeOutcomes([outcome])
                } catch {
                    storeOutcomes([ComparisonCopyOutcome(
                        id: original.id, status: "inspect", destination: original.destination,
                        message: error.localizedDescription
                    )])
                }
                applying = false
                refresh()
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func display(_ path: Data) -> String {
        String(data: path, encoding: .utf8)
            ?? "[non-UTF-8 path: \(path.map { String(format: "%02x", $0) }.joined())]"
    }

    private func compare() {
        guard let seconds = UInt64(tolerance) else { return }
        if openedPair != nil, openedPair?.scope == nil { return }
        generation += 1
        let request = generation
        loading = true
        report = nil
        selected.removeAll()
        showCopyResults = false
        error = nil
        var arguments = openedPair?.scope.map { [Data("--recheck-pair".utf8), $0] } ?? [currentLeft, currentRight]
        arguments += [Data("--tolerance-seconds".utf8), Data(String(seconds).utf8)]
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
