import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct ComparisonRequest: Identifiable {
    let id = UUID()
    let leftPath: Data
    let rightPath: Data
    let selectedPair: (left: Item, right: Item)?

    init(left: PaneModel, right: PaneModel) {
        leftPath = left.navigation.rawPath
        rightPath = right.navigation.rawPath
        if let leftFile = left.selectedFile, let rightFile = right.selectedFile {
            selectedPair = (leftFile, rightFile)
        } else {
            selectedPair = nil
        }
    }
}

private struct ComparisonCopy: Decodable {
    let direction: CopyDirection
    let source: String
    let destination: String
    let evidence: String
}

private struct ComparisonReplacementApproval: Decodable {
    let approval: String
    let source: String
    let destination: String
    let recovery: String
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
        case "replaced": description = "Replaced"
        case "blocked": description = "Skipped"
        case "cancelled": description = "Copy cancelled"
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
        let replacements: [ComparisonCopy]?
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
    private struct Replacement {
        let copy: ComparisonCopy
        let recovery: Data
        let approval: ComparisonReplacementApproval
    }

    let leftPath: Data
    let rightPath: Data
    let selectedPair: (left: Item, right: Item)?
    let recoveryFolder: Data?
    let refresh: () -> Void
    @ObservedObject var imageOverlay: ImageOverlayModel
    var runOnAppear = false
    var initialPair: SavedComparisonPair? = nil
    @Environment(\.dismiss) private var dismiss
    @AppStorage(SavedComparisonPair.storageKey) private var savedPairData = Data()
    @AppStorage(Self.outcomeKey) private var outcomeData = Data()
    @State private var openedPair: SavedComparisonPair?
    @State private var direction = CopyDirection.leftToRight
    @State private var selected = Set<Int>()
    @State private var review: [ComparisonCopy]?
    @State private var replacement: Replacement?
    @State private var preparingReplacement = false
    @State private var showHistory = false
    @State private var applying = false
    @State private var copyCancelInput: Pipe?
    @State private var stoppingCopies = false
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
    @State private var pdfOverlayOpen = false
    @State private var comparedFieldFormat: FieldComparisonSheet.Format?
    @State private var documentDiff: TextDiffRequest?
    @State private var documentDiffWorker = ListingWorker()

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
            if let replacement { replacementView(replacement) }
            else if let review { approvalView(review) }
            else { comparisonView }
        }
        .padding(16)
        .frame(minWidth: 630, minHeight: 420)
        .interactiveDismissDisabled(applying)
        .sheet(isPresented: $overlayOpen) { ImageOverlaySheet(model: imageOverlay) }
        .sheet(isPresented: $pdfOverlayOpen) {
            if let (left, right) = selectedPair { PDFOverlaySheet(left: left.fileURL, right: right.fileURL) }
        }
        .sheet(item: $comparedFieldFormat) { format in
            if let (left, right) = selectedPair {
                FieldComparisonSheet(format: format, left: left.fileURL, right: right.fileURL)
            }
        }
        .sheet(item: $documentDiff) { request in
            TextDiffSheet(request: request, worker: documentDiffWorker, saved: {}, allowsMerge: false)
        }
        .sheet(isPresented: $showHistory) {
            ManualChangeHistorySheet(recoveryRoot: recoveryFolder, onFileChange: refresh)
        }
        .onChange(of: recursive) { _ in invalidateReport() }
        .onChange(of: tolerance) { _ in invalidateReport() }
        .onChange(of: verifyContents) { _ in invalidateReport() }
        .onChange(of: exclusions) { _ in invalidateReport() }
        .onChange(of: direction) { _ in selected.removeAll() }
        .onAppear {
            visible = true
            if let initialPair, openedPair == nil { openPair(initialPair) }
            else if runOnAppear, report == nil { compare() }
        }
        .onDisappear {
            visible = false
            generation += 1
            if applying { stopCopies() }
            else { worker.cancel() }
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
            if preparingReplacement { ProgressView("Reviewing replacement…") }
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
                    if count > 0 {
                        Text("\(count) \(count == 1 ? "file eligible" : "files eligible") for a new copy.")
                            .foregroundStyle(.secondary)
                    }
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
                if showCopyResults {
                    Button("Manual Change History…") { showHistory = true }
                }

                if let (left, right) = selectedPair, openedPair == nil {
                    let leftType = left.fileURL.pathExtension.lowercased()
                    let rightType = right.fileURL.pathExtension.lowercased()
                    let textDiff = TextDiffRequest.selectedPair(left: left, right: right)
                    if leftType == "json" || rightType == "json" {
                        Button("JSON Fields…") { comparedFieldFormat = .json }.disabled(saving)
                    } else if leftType == "csv" || rightType == "csv" {
                        Button("CSV Cells…") { comparedFieldFormat = .csv }.disabled(saving)
                    } else if leftType == "pdf", rightType == "pdf" {
                        Button("PDF Overlay…") { pdfOverlayOpen = true }.disabled(saving)
                    } else if let bodyText = textDiff.bodyText {
                        Button("\(bodyText.title)…") {
                            documentDiff = textDiff
                        }
                        .disabled(saving)
                    } else {
                        Button("Image Overlay…") {
                            imageOverlay.load(left: left.fileURL, right: right.fileURL)
                            overlayOpen = true
                        }
                        .disabled(imageOverlay.loading || saving)
                    }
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
        .disabled(preparingReplacement)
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
            } else if let candidate = entry.replacements?.first(where: { $0.direction == direction }) {
                HStack {
                    Text("Destination occupied — \(candidate.destination)")
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Review Replacement…") { requestReplacement(candidate) }
                        .buttonStyle(.borderless)
                }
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

    private func replacementView(_ replacement: Replacement) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Approve replacement").font(.headline)
            Text(replacement.copy.direction.label).foregroundStyle(.secondary)
            Text("Source\n\(replacement.approval.source)").textSelection(.enabled)
            Text("Occupied destination\n\(replacement.approval.destination)").textSelection(.enabled)
            Text("Recovery folder\n\(replacement.approval.recovery)").textSelection(.enabled)
            Text("PairFinder moves the existing file to Recovery before placing the copy. Undo is available in Manual Change History.")
            Spacer()
            if applying { ProgressView("Replacing file…") }
            HStack {
                Spacer()
                Button("Cancel") { self.replacement = nil }
                    .keyboardShortcut(.cancelAction)
                    .disabled(applying)
                Button("Replace File") { replace(replacement) }
                    .disabled(applying)
            }
        }
    }

    private func approvalView(_ copies: [ComparisonCopy]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Approve \(copies.count) \(copies.count == 1 ? "copy" : "copies")").font(.headline)
            Text(direction.label).foregroundStyle(.secondary)
            Text("PairFinder rechecks each source and creates only new files at these destinations. Review the outcomes before retrying any skipped copy.")
            List(copies.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent("Source", value: copies[index].source)
                    LabeledContent("New copy", value: copies[index].destination)
                }
                .textSelection(.enabled)
            }
            if applying {
                ProgressView(stoppingCopies ? "Stopping copies…" : "Copying… \(copyProgress) of \(copies.count)")
            }
            HStack {
                Spacer()
                Button(applying ? "Stop Copying" : "Cancel") {
                    if applying { stopCopies() }
                    else { review = nil }
                }
                .keyboardShortcut(.cancelAction)
                .disabled(stoppingCopies)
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
        guard savedPairs.contains(pair) else {
            invalidateReport()
            error = "This saved pair changed. Reopen the saved pair for a fresh review."
            return
        }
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

    private func requestReplacement(_ copy: ComparisonCopy) {
        guard !preparingReplacement, !applying else { return }
        preparingReplacement = true
        choosePrivateRecoveryFolder("Choose a private Recovery folder on the destination’s volume") { recovery in
            guard let recovery else {
                preparingReplacement = false
                return
            }
            do {
                let journal = try FileOperations.journalURL()
                let arguments = [Data("--review-replacement".utf8), Data(copy.evidence.utf8), recovery]
                    + pairArguments + [Data("--protect".utf8), Data(journal.path.utf8)]
                    + replacementProtections(using: recovery)
                error = nil
                worker.submit(executable: executable, arguments: arguments) { result in
                    preparingReplacement = false
                    guard visible else { return }
                    do {
                        let response = try result.get()
                        if let approval = try? JSONDecoder().decode(ComparisonReplacementApproval.self, from: response) {
                            replacement = Replacement(copy: copy, recovery: recovery, approval: approval)
                        } else {
                            error = try JSONDecoder().decode(ComparisonCopyOutcome.self, from: response).message
                                ?? "PairFinder could not review this replacement."
                        }
                    } catch {
                        self.error = error.localizedDescription
                    }
                }
            } catch {
                preparingReplacement = false
                self.error = error.localizedDescription
            }
        }
    }

    private var pairArguments: [Data] {
        openedPair?.scope.map { [Data("--pair".utf8), $0] } ?? []
    }

    private func replacementProtections(using recovery: Data) -> [Data] {
        guard let recoveryFolder, recoveryFolder != recovery else { return [] }
        return [Data("--protect".utf8), recoveryFolder]
    }

    private func replace(_ replacement: Replacement) {
        guard !applying else { return }
        if let openedPair, !savedPairs.contains(openedPair) {
            self.replacement = nil
            invalidateReport()
            error = "This saved pair changed. Reopen the saved pair for a fresh review."
            return
        }
        do {
            let journal = try FileOperations.journalURL()
            try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
            let arguments = [Data("--replace-copy".utf8), Data(replacement.copy.evidence.utf8),
                             Data(replacement.approval.approval.utf8), replacement.recovery, Data(journal.path.utf8)]
                + pairArguments + replacementProtections(using: replacement.recovery)
            let id = UUID()
            let destination = replacement.approval.destination
            let inspect = ComparisonCopyOutcome(
                id: id, status: "inspect", destination: destination,
                message: "Check the destination and Manual Change History to confirm the replacement outcome."
            )
            applying = true
            storeOutcomes([inspect])
            worker.submit(executable: executable, arguments: arguments) { result in
                if var outcome = try? JSONDecoder().decode(ComparisonCopyOutcome.self, from: result.get()) {
                    outcome.id = id
                    storeOutcomes([outcome])
                }
                applying = false
                self.replacement = nil
                invalidateReport()
                showCopyResults = true
                refresh()
            }
        } catch {
            self.replacement = nil
            self.error = error.localizedDescription
        }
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
            if openedPair != nil {
                try FileManager.default.createDirectory(at: journal.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            var copyOptions = [Data((openedPair == nil ? "--protect" : "--journal").utf8), Data(journal.path.utf8)]
            if let recoveryFolder {
                copyOptions += [Data("--protect".utf8), recoveryFolder]
            }
            applying = true
            copyProgress = 0
            applyNext(copies, at: 0, copyOptions: copyOptions)
        } catch {
            self.error = error.localizedDescription
            review = nil
        }
    }

    private func applyNext(_ copies: [ComparisonCopy], at index: Int, copyOptions: [Data]) {
        guard index < copies.count else {
            applying = false
            stoppingCopies = false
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
        let arguments = [Data("--copy".utf8), Data(item.evidence.utf8)] + pairArguments
            + [Data("--cancel-stdin".utf8)] + copyOptions
        let stop: (ComparisonCopyOutcome) -> Void = { outcome in
            let skipped = copies.dropFirst(index + 1).map { remaining in
                ComparisonCopyOutcome(id: UUID(), status: "blocked", destination: remaining.destination,
                                      message: "Copy stopped before this file.")
            }
            storeOutcomes([outcome] + skipped)
            applyNext(copies, at: copies.count, copyOptions: copyOptions)
        }
        if let openedPair, !savedPairs.contains(openedPair) {
            stop(ComparisonCopyOutcome(id: id, status: "stopped", destination: item.destination,
                                       message: "This saved pair changed. Reopen it for a fresh review."))
            return
        }
        let input = Pipe()
        copyCancelInput = input
        worker.submit(executable: executable, arguments: arguments, input: input) { result in
            try? input.fileHandleForWriting.close()
            copyCancelInput = nil
            do {
                var outcome = try JSONDecoder().decode(ComparisonCopyOutcome.self, from: result.get())
                outcome.id = id
                if stoppingCopies || outcome.status == "cancelled" || outcome.status == "stopped"
                    || (openedPair != nil && outcome.status == "inspect") {
                    stop(outcome)
                    return
                }
                storeOutcomes([outcome])
                applyNext(copies, at: index + 1, copyOptions: copyOptions)
            } catch {
                // The helper may have published the active item before it stopped.
                let interrupted = ComparisonCopyOutcome(
                    id: id, status: "inspect", destination: item.destination, message: error.localizedDescription
                )
                stop(interrupted)
            }
        }
    }

    private func stopCopies() {
        guard let copyCancelInput, !stoppingCopies else { return }
        stoppingCopies = true
        // The helper reports whether the stop arrived before publication.
        try? copyCancelInput.fileHandleForWriting.write(contentsOf: Data([1]))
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
        choosePrivateRecoveryFolder("Choose a private Recovery folder on the copy’s volume") { recovery in
            guard let recovery else {
                pendingUndo = nil
                return
            }
            undoRecoveryFolder = recovery
            confirmUndo = true
        }
    }

    private func choosePrivateRecoveryFolder(_ title: String, completion: @escaping (Data?) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.resolvesAliases = false
        panel.begin { response in
            guard visible, response == .OK, let url = panel.url else {
                completion(nil)
                return
            }
            completion(url.withUnsafeFileSystemRepresentation { pointer in
                pointer.map { Data(bytes: $0, count: strlen($0)) }
            })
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
        if let pair = openedPair ?? initialPair {
            guard savedPairs.contains(pair) else {
                invalidateReport()
                error = "This saved pair changed. Reopen the saved pair for a fresh review."
                return
            }
            guard pair.scope != nil else { return }
        }
        generation += 1
        let request = generation
        loading = true
        report = nil
        selected.removeAll()
        showCopyResults = false
        error = nil
        let locations = openedPair?.scope.map { [Data("--recheck-pair".utf8), $0] } ?? [currentLeft, currentRight]
        let arguments = locations + SavedComparisonPair.comparisonOptions(
            seconds: seconds, recursive: recursive, verifyContents: verifyContents, exclusions: exclusions
        )
        worker.submit(executable: executable, arguments: arguments) { result in
            guard generation == request else { return }
            loading = false
            do { report = try JSONDecoder().decode(ComparisonReport.self, from: result.get()) }
            catch { self.error = error.localizedDescription }
        }
    }
}
