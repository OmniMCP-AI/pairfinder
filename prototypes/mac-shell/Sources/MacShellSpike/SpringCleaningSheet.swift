import AppKit
import Foundation
import PaneNavigation
import SwiftUI

struct SpringCleaningSheet: View {
    let request: SpringCleaningRequest
    let worker: ListingWorker
    var recoveryFolder: Binding<Data?>? = nil
    var space: SpaceModel? = nil
    var folderGrowth: CleanupFolderGrowth? = nil
    var onChange: () -> Void = {}
    var onReview: () -> Void = {}

    private enum Input { case exclusions, refinement }
    private struct RefinementConsent: Identifiable {
        let id = UUID()
        let prompt: String
    }

    @Environment(\.dismiss) private var dismiss
    @FocusState private var input: Input?
    @State private var report: CleaningReport?
    @State private var error: String?
    @State private var loading = false
    @State private var exclusions = ""
    @State private var refinement = ""
    @State private var refinementError: String?
    @State private var refinementConsent: RefinementConsent?
    @State private var suggestedGrouping: DraftGrouping?
    @State private var suggestedEdit: CleaningDraft.Refinement?
    @State private var refinementTask: Task<Void, Never>?
    @State private var draftsWithCustomersOverride: Bool?
    @State private var correctionVisit = UUID()
    @State private var preferenceScope: Data?
    @State private var savedGrouping: SpringCleaningPreferences.Preference?
    @State private var groupingOffer: DraftGrouping?
    @State private var workflowOffer: DraftGrouping?
    @State private var groupingPreferencesOpen = false
    @State private var cleanupAdviceOpen = false
    @State private var folderApproved = false
    @State private var exportRecipe: SpringCleaningSkill.Recipe?
    @State private var exportMessage: String?
    @State private var editingPurpose = false
    @State private var selected: Int?
    @State private var previewedEntry: Int?
    @State private var archiveRequest: ColdStorageRequest?
    @State private var localRecoveryFolder: Data?
    @State private var checkingArchiveSource = false
    @State private var archiveMessage: String?
    @State private var draft = CleaningDraft()
    @State private var draftRevision = UUID()
    @State private var proposedFolder: [String] = []
    @State private var draftError: String?
    @State private var draftEditor: CleaningDraftEditor.Request?
    @State private var reviewID = UUID()
    @State private var approvalPipe: Pipe?
    @State private var output = Data()
    @State private var approval: CleaningApproval?
    @State private var checkingDestinations = false
    @State private var destinationPreview: CleaningDestinationPreview?
    @State private var batchRunning = false
    @State private var batchMessage: String?
    @State private var historyOpen = false
    @State private var approvalExpired = false

    private let groupingPreferences = SpringCleaningPreferences()

    private var draftsWithCustomers: Bool {
        draftsWithCustomersOverride ?? request.skill?.draftsWithCustomers ?? savedGrouping?.grouping.draftsWithCustomers ?? false
    }

    private var selectedEntry: CleaningReport.Entry? {
        guard let report, let selected, report.entries.indices.contains(selected) else { return nil }
        return report.entries[selected]
    }

    private var previewOpen: Bool { selected != nil && selected == previewedEntry }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Spring Cleaning").font(.headline)
            if let skill = request.skill {
                Text("Skill “\(skill.name)” · \(draftsWithCustomers ? "Drafts under each customer" : "Drafts grouped together")")
                    .textSelection(.enabled)
                if !folderApproved {
                    Text("Select Review Folder to approve a read-only preview of the folder below.")
                        .foregroundStyle(.secondary)
                }
            }
            Text(request.folder ?? "Folder with a non-UTF-8 path")
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Text(request.skill != nil
                 ? "Scans local names and metadata up to 1,000 entries and 6 levels."
                 : "Scans local names and metadata up to 1,000 entries and 6 levels. Space previews the selected original.")
                .foregroundStyle(.secondary)
            HStack {
                TextField("Exclude relative paths (one per line)", text: exclusionInput, axis: .vertical)
                    .lineLimit(1...3)
                    .focused($input, equals: .exclusions)
                Button("Review Folder") {
                    folderApproved = true
                    load()
                }
            }.disabled(batchRunning)
            if batchRunning {
                ProgressView("Applying selected changes…")
            } else if loading {
                ProgressView("Reviewing folder…")
            } else if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            } else if let report {
                purpose(report)
                HStack {
                    TextField("Try “Leave scan-017.pdf where it is”", text: refinementInput)
                        .focused($input, equals: .refinement)
                        .onSubmit(refine)
                        .help("Try “Group drafts together” or “Move Acme draft 2.docx to Acme/Drafts/”.")
                    Button("Refine", action: refine).disabled(refinement.isEmpty)
                    Button("Refine with Ollama…") {
                        refinementConsent = RefinementConsent(prompt: refinement.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                    .disabled(refinement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || refinementTask != nil)
                }
                if refinementTask != nil {
                    HStack {
                        ProgressView("Waiting for Ollama…").controlSize(.small)
                        Button("Cancel Refinement", action: cancelModelRefinement)
                    }
                }
                if let refinementError { Text(refinementError).foregroundStyle(.secondary) }
                if let suggestedGrouping {
                    HStack {
                        Text(suggestedGrouping == .customer
                             ? "Ollama suggested keeping drafts under each customer."
                             : "Ollama suggested putting drafts in one shared area.")
                        Button("Use Grouping in Preview") { previewGrouping(suggestedGrouping) }
                        Button("Dismiss") { self.suggestedGrouping = nil }
                    }
                }
                if let suggestedEdit {
                    HStack {
                        Text(suggestedEdit.message).textSelection(.enabled)
                        if let conflict = suggestedEdit.conflict {
                            Text("Current edit · \(conflict)").foregroundStyle(.secondary).textSelection(.enabled)
                        } else {
                            Button("Update Preview") {
                                guard approvalPipe != nil else { return }
                                updateDraft {
                                    try draft.useRefinement(suggestedEdit, root: request.root, report: report)
                                    refinement = ""
                                }
                            }
                            .disabled(approvalPipe == nil)
                        }
                        Button("Dismiss") { self.suggestedEdit = nil }
                    }
                }
                groupingPreference
                workflowSuggestion
                if let reason = report.plan?.unavailable { Text(reason).foregroundStyle(.secondary) }
                if let entry = selectedEntry, let skip = report.plan?.skipped.first(where: {
                    $0.source.map { Data($0.utf8) } == entry.pathBytes
                }) {
                    Text(skip.reason).foregroundStyle(.secondary)
                }
                if approvalExpired { Text("This review expired. Review the folder again to apply changes.").foregroundStyle(.secondary) }
                simulation(report)
            }
            Spacer(minLength: 0)
            if let archiveMessage { Text(archiveMessage).foregroundStyle(.secondary) }
            if let exportMessage { Text(exportMessage).foregroundStyle(.secondary) }
            if let batchMessage { Text(batchMessage).textSelection(.enabled) }
            HStack {
                Button("Export Skill…", action: exportSkill)
                    .disabled(exportRecipe == nil || batchRunning)
                if request.skill == nil {
                    Button("Folder Memory…") {
                        cancelModelRefinement()
                        editingPurpose = true
                    }
                        .disabled(batchRunning || loading || request.folder == nil)
                    Button("Spring Cleaning Preferences…") {
                        cancelModelRefinement()
                        groupingPreferencesOpen = true
                    }
                        .disabled(batchRunning || loading)
                }
                if space != nil, request.skill == nil {
                    Button("Cleanup Advice…") { cleanupAdviceOpen = true }
                        .disabled(batchRunning || loading || adviceReport == nil)
                }
                Spacer()
                if request.skill == nil {
                    Button(previewOpen ? "Hide Preview" : "Preview") {
                        previewedEntry = previewOpen ? nil : selected
                    }
                    .keyboardShortcut(.space, modifiers: [])
                    .disabled(selectedEntry == nil || input != nil)
                    Button("History…") { historyOpen = true }.disabled(batchRunning)
                }
                if batchRunning {
                    Button("Stop") { stopBatch() }
                } else {
                    Button("Close") {
                        cancelModelRefinement()
                        dismiss()
                    }.keyboardShortcut(.cancelAction)
                    if request.skill == nil {
                        Button("Review Changes…") { reviewChanges() }
                            .disabled(approvalPipe == nil || !hasProposedChanges)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 900, height: 610)
        .onAppear(perform: load)
        .onChange(of: selected) { _ in
            previewedEntry = nil
            archiveMessage = nil
        }
        .onChange(of: request.id) { _ in cancelModelRefinement() }
        .interactiveDismissDisabled(batchRunning)
        .onDisappear { cancelReview() }
        .sheet(item: $refinementConsent) { consent in
            OllamaConsentSheet(title: "Send Refinement to Ollama", prompt: consent.prompt, sendTitle: "Send Refinement") { model in
                guard refinementConsent?.id == consent.id else { return }
                refinementConsent = nil
                refineWithModel(consent.prompt, model: model)
            }
        }
        .sheet(item: $approval, onDismiss: approvalSheetClosed) { review in
            CleaningPlanSheet(review: review, destinationPreview: $destinationPreview, checkingDestinations: $checkingDestinations,
                reviewDestinations: { edits in reviewDestinations(review, edits: edits) },
                apply: { selection in apply(review, selection: selection) }
            )
        }
        .sheet(item: $draftEditor) { editor in
            CleaningDraftEditor(request: editor)
        }
        .sheet(isPresented: $cleanupAdviceOpen) {
            if let space, let report = adviceReport, let identity = report.rootIdentity, let scope = preferenceScope {
                CleanupAdviceSheet(root: request.root, folder: String(decoding: scope, as: UTF8.self),
                                   identity: identity, entries: adviceEntries(report), limited: report.limited,
                                   growth: matchingGrowth(identity), space: space)
            }
        }
        .sheet(isPresented: $historyOpen) {
            CleaningHistorySheet(onChange: onChange)
        }
        .sheet(item: $archiveRequest) { request in
            ColdStorageSheet(request: request, recoveryFolder: recoveryFolder ?? $localRecoveryFolder, didWrite: onChange)
        }
        .sheet(isPresented: $groupingPreferencesOpen, onDismiss: groupingPreferencesClosed) {
            SpringCleaningPreferencesSheet(preferences: groupingPreferences)
        }
        .sheet(isPresented: $editingPurpose, onDismiss: load) {
            if let folder = request.folder {
                PurposeSheet(folder: folder, suggestedPurpose: report?.suggestedPurpose)
            }
        }
    }

    private var adviceReport: CleaningReport? {
        guard let report, report.rootIdentity != nil, preferenceScope != nil,
              let plan = report.plan, plan.unavailable == nil else { return nil }
        return report
    }

    private func matchingGrowth(_ identity: CleaningPreviewSource.RootIdentity) -> DiskUsageHistory.Change? {
        guard let folderGrowth, folderGrowth.device == identity.device, folderGrowth.inode == identity.inode,
              folderGrowth.revision == DiskUsageHistory.shared.revision else { return nil }
        return folderGrowth.change
    }

    private func adviceEntries(_ report: CleaningReport) -> [CleaningReport.Entry] {
        let skipped = Set((report.plan?.skipped ?? []).map { CleanupAdvice.pathID($0.source) })
        let kept = draft.project(root: request.root, report: report).kept
        return report.entries.filter { entry in
            guard entry.cleanupEligible == true, [.preserve, .archiveCandidate, .uncertain].contains(entry.status),
                  !entry.path.contains(where: { $0.hasPrefix(".") || $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }),
                  !skipped.contains(CleanupAdvice.pathID(entry.path)) else { return false }
            return !kept.contains(entry.pathBytes)
        }
    }

    @ViewBuilder
    private var groupingPreference: some View {
        if let groupingOffer, let scope = preferenceScope,
           groupingOffer.draftsWithCustomers == draftsWithCustomers {
            HStack {
                Text("Remember this draft grouping for this folder and its subfolders?")
                    .foregroundStyle(.secondary)
                Button("Remember") {
                    cancelModelRefinement()
                    groupingPreferences.remember(groupingOffer, in: scope, visit: correctionVisit)
                    savedGrouping = groupingPreferences.preference(for: scope)
                    if savedGrouping?.grouping == groupingOffer { draftsWithCustomersOverride = nil }
                    refreshSuggestions()
                }
                Button("Dismiss") {
                    groupingPreferences.decline(groupingOffer, in: scope, visit: correctionVisit)
                    refreshSuggestions()
                }
                .accessibilityLabel("Dismiss draft grouping suggestion")
            }.buttonStyle(.borderless)
        } else if let savedGrouping, draftsWithCustomersOverride == nil {
            Text("Remembered draft grouping from \(savedGrouping.path)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private var workflowSuggestion: some View {
        if let workflowOffer, let scope = preferenceScope,
           workflowOffer.draftsWithCustomers == draftsWithCustomers {
            HStack {
                Text("Save this recurring draft review as a reusable skill?")
                    .foregroundStyle(.secondary)
                Button("Save as Skill…", action: exportSkill)
                Button("Dismiss") {
                    groupingPreferences.dismissWorkflowSuggestion(workflowOffer, in: scope, visit: correctionVisit)
                    refreshSuggestions()
                }
                .accessibilityLabel("Dismiss workflow suggestion")
            }.buttonStyle(.borderless)
        }
    }

    private func refreshSuggestions() {
        groupingOffer = preferenceScope.flatMap { groupingPreferences.suggestion(in: $0, visit: correctionVisit) }
        workflowOffer = preferenceScope.flatMap { groupingPreferences.workflowSuggestion(in: $0, visit: correctionVisit) }
    }

    private func groupingPreferencesClosed() {
        guard let scope = preferenceScope else { return }
        let updated = groupingPreferences.preference(for: scope)
        refreshSuggestions()
        if updated != savedGrouping, report != nil {
            draftsWithCustomersOverride = nil
            load()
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
                if request.skill == nil {
                    Button("Review and Remember…") {
                        cancelModelRefinement()
                        editingPurpose = true
                    }
                        .disabled(request.folder == nil || report.purposeError != nil)
                }
            }
            let names = report.purposeEvidence.map { $0.joined(separator: "/") }.joined(separator: ", ")
            Text("Filename evidence: \(names)").font(.caption).lineLimit(2).textSelection(.enabled)
        }
        if let error = report.purposeError {
            Text("Folder memory unavailable. \(error)").foregroundStyle(.secondary)
        }
    }

    private func simulation(_ report: CleaningReport) -> some View {
        let projection = draft.project(root: request.root, report: report)
        let canEdit = request.skill == nil && approvalPipe != nil
        return VStack(alignment: .leading, spacing: 8) {
            Text(summary(report, projection)).foregroundStyle(.secondary)
            if !projection.messages.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(projection.messages.enumerated()), id: \.offset) { item in
                            Text(item.element).textSelection(.enabled)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: projection.messages.count == 1 ? 26 : 55)
                .foregroundStyle(projection.hasConflicts ? Color.red : Color.secondary)
            }
            if let draftError { Text(draftError).foregroundStyle(.red).textSelection(.enabled) }
            HSplitView {
                CleaningTree(title: "Original", entries: report.entries, projection: nil, selected: $selected, folder: nil)
                CleaningTree(title: "Proposed", entries: report.entries, projection: projection, selected: $selected,
                             folder: $proposedFolder, dragToken: canEdit ? dragToken : nil,
                             onMove: canEdit ? { token, folder in drop(token, into: folder, report: report) } : nil,
                             onEditFolder: canEdit ? { path in editProposedFolder(path, report: report) } : nil)
                if previewOpen, let selected, let entry = selectedEntry {
                    VStack(alignment: .leading, spacing: 8) {
                        preview(entry, projection)
                        if let source = report.previewSource(root: request.root, entryAt: selected) {
                            CleaningContentPreview(source: source)
                        }
                    }
                    .frame(minWidth: 280, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
            if request.skill == nil {
                HStack {
                    Button("Propose Folder…") { editFolder(report) }
                        .disabled(approvalPipe == nil)
                    Button("Edit Destination…") { editSelectedDestination(report, projection) }
                        .keyboardShortcut(.return, modifiers: [.command])
                        .disabled(approvalPipe == nil || selectedEntry.flatMap(projection.destination(for:)) == nil)
                    Button("Undo Edit") { updateDraft { draft.undo() } }
                        .keyboardShortcut("z", modifiers: [.command])
                        .disabled(!draft.canUndo || input != nil)
                    Button("Reset Edits") { updateDraft { draft.reset() } }
                        .disabled(!draft.hasEdits)
                }
                if let entry = selectedEntry {
                    HStack {
                        if entry.revision != nil {
                            Toggle("Keep selected file in place", isOn: keepBinding(for: entry, in: report, projection))
                            if projection.edited.contains(entry.pathBytes) {
                                Button("Use Suggestion") {
                                    updateDraft { draft.restoreSuggestion(for: entry) }
                                }
                                .help("Discard the manual edit for this original.")
                            }
                        }
                        if let selected, let source = report.archiveSource(root: request.root, entryAt: selected) {
                            Button("Review in Cold Storage…") { reviewArchive(source, at: selected) }
                                .disabled(checkingArchiveSource)
                        }
                    }
                }
            }
        }
    }

    private var dragToken: String { "\(reviewID.uuidString)/\(draftRevision.uuidString)" }

    private func drop(_ token: String, into folder: [String], report: CleaningReport) -> Bool {
        let prefix = dragToken + "/"
        guard request.skill == nil, approvalPipe != nil, token.hasPrefix(prefix) else { return false }
        let payload = token.dropFirst(prefix.count)
        let projection = draft.project(root: request.root, report: report)
        let folderPrefix = "folder/"
        if payload.hasPrefix(folderPrefix) {
            guard let index = Int(payload.dropFirst(folderPrefix.count)), projection.folders.indices.contains(index) else { return false }
            let path = projection.folders[index]
            guard let name = path.last else { return false }
            relocateProposedFolder(path, to: folder + [name], report: report)
        } else {
            guard let index = Int(payload), report.entries.indices.contains(index) else { return false }
            let entry = report.entries[index]
            guard let filename = projection.destination(for: entry)?.last else { return false }
            updateDraft { try draft.change(.destination(folder + [filename]), entry: entry, root: request.root, report: report) }
        }
        return draftError == nil
    }

    private func editProposedFolder(_ path: [String], report: CleaningReport) {
        guard let name = path.last else { return }
        cancelModelRefinement()
        let revision = draftRevision
        let id = reviewID
        draftEditor = CleaningDraftEditor.Request(title: "Edit Proposed Folder", folder: path.dropLast().joined(separator: "/"),
                                                   name: name, isFolder: true) { folder, name in
            guard id == reviewID, revision == draftRevision else { return }
            relocateProposedFolder(path, to: folder + [name], report: report)
        }
    }

    private func relocateProposedFolder(_ path: [String], to destination: [String], report: CleaningReport) {
        updateDraft {
            try draft.relocateFolder(path, to: destination, root: request.root, report: report)
            if CleaningDraft.pathID(proposedFolder).starts(with: CleaningDraft.pathID(path)) {
                proposedFolder = destination + proposedFolder.dropFirst(path.count)
            }
        }
    }

    private func editFolder(_ report: CleaningReport) {
        cancelModelRefinement()
        let revision = draftRevision
        let id = reviewID
        let projection = draft.project(root: request.root, report: report)
        let folderID = CleaningDraft.pathID(proposedFolder)
        let shown = report.entries.contains { $0.directory && $0.pathBytes == folderID }
            || projection.folders.contains { CleaningDraft.pathID($0).starts(with: folderID) }
            || report.entries.contains { entry in
                guard let destination = projection.destination(for: entry) else { return false }
                return CleaningDraft.pathID(Array(destination.dropLast())).starts(with: folderID)
            }
        let prefix = shown ? proposedFolder : []
        draftEditor = CleaningDraftEditor.Request(title: "Propose Folder", folder: prefix.joined(separator: "/"),
                                                   name: "", isFolder: true) { folder, name in
            guard id == reviewID, revision == draftRevision else { return }
            updateDraft { try draft.addFolder(folder + [name], root: request.root, report: report) }
        }
    }

    private func editSelectedDestination(_ report: CleaningReport, _ projection: CleaningDraft.Projection) {
        guard let entry = selectedEntry, let path = projection.destination(for: entry), let name = path.last else { return }
        cancelModelRefinement()
        let revision = draftRevision
        let id = reviewID
        draftEditor = CleaningDraftEditor.Request(title: "Edit Proposed Destination", folder: path.dropLast().joined(separator: "/"),
                                                   name: name, isFolder: false) { folder, name in
            guard id == reviewID, revision == draftRevision else { return }
            updateDraft { try draft.change(.destination(folder + [name]), entry: entry, root: request.root, report: report) }
        }
    }

    private func updateDraft(_ change: () throws -> Void) {
        cancelModelRefinement()
        draftError = nil
        do {
            try change()
            draftRevision = UUID()
            batchMessage = nil
            approval = nil
        } catch {
            draftError = error.localizedDescription
        }
    }

    private func summary(_ report: CleaningReport, _ projection: CleaningDraft.Projection) -> String {
        let unresolved = report.entries.count { [.missing, .uncertain, .unavailable].contains($0.status) }
        let skipped = report.entries.count { [.excluded, .unchecked].contains($0.status) }
        let drafts = draftsWithCustomers ? "Drafts under each customer." : "Drafts grouped together."
        let limit = report.limited ? " Scan limit reached. Some paths remained unchecked." : ""
        let creates = Set((projection.moves.flatMap(\.creates) + projection.folders).map(CleaningDraft.pathID)).count
        let available = report.plan == nil ? projection.locationCount : projection.moves.count
        let conflicts = projection.conflictedSources.count + projection.folders.count - projection.creatableFolders.count
        return "\(available) proposed moves · \(creates) proposed folders · \(projection.kept.count) kept in place · \(conflicts) need review · \(unresolved) unresolved · \(skipped) skipped. \(drafts)\(limit)"
    }

    private func preview(_ entry: CleaningReport.Entry, _ projection: CleaningDraft.Projection) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.status.label).font(.headline)
            Text(entry.path.joined(separator: "/")).textSelection(.enabled)
            if let size = entry.size { Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
            if projection.kept.contains(entry.pathBytes) {
                Text("Kept in its original location.")
            } else if let proposed = projection.destination(for: entry) {
                Text("Proposed location: \(proposed.joined(separator: "/"))").textSelection(.enabled)
            }
            Text(entry.reason).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    }

    private func keepBinding(for entry: CleaningReport.Entry, in report: CleaningReport, _ projection: CleaningDraft.Projection) -> Binding<Bool> {
        Binding(get: { projection.kept.contains(entry.pathBytes) }, set: { keep in
            updateDraft {
                if keep {
                    try draft.change(.exclude, entry: entry, root: request.root, report: report)
                } else {
                    draft.restoreSuggestion(for: entry)
                }
            }
        })
    }

    private var exclusionInput: Binding<String> {
        Binding(get: { exclusions }, set: { text in
            guard text != exclusions else { return }
            exclusions = text
            cancelReview()
            loading = false
            report = nil
            exportRecipe = nil
            selected = nil
            error = nil
        })
    }

    private var refinementInput: Binding<String> {
        Binding(get: { refinement }, set: { text in
            guard text != refinement else { return }
            cancelModelRefinement()
            refinementError = nil
            refinement = text
        })
    }

    private func refine() {
        cancelModelRefinement()
        let instruction = refinement.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        switch instruction {
        case "keep drafts under each customer":
            previewGrouping(.customer)
        case "group drafts together":
            previewGrouping(.together)
        default:
            guard let report else { return }
            do {
                if let suggestion = try draft.suggestRefinement(refinement, root: request.root, report: report) {
                    guard request.skill == nil, approvalPipe != nil else {
                        refinementError = "Start an editable folder review to change a specific file."
                        return
                    }
                    refinementError = nil
                    suggestedEdit = suggestion
                } else {
                    refinementError = "Try “Group drafts together”, “Leave scan-017.pdf where it is”, or “Move Acme draft 2.docx to Acme/Drafts/”."
                }
            } catch {
                refinementError = error.localizedDescription
            }
        }
    }

    private func refineWithModel(_ prompt: String, model: String) {
        guard report != nil, !loading, !batchRunning, approval == nil, refinementTask == nil else { return }
        let id = reviewID
        refinementError = nil
        suggestedEdit = nil
        refinementTask = Task { @MainActor in
            do {
                let withCustomers = try await LocalQuestionModel.draftsWithCustomers(refinement: prompt, model: model)
                guard id == reviewID, !Task.isCancelled else { return }
                refinementTask = nil
                suggestedGrouping = withCustomers ? .customer : .together
            } catch {
                guard id == reviewID, !Task.isCancelled else { return }
                refinementTask = nil
                switch error {
                case LocalQuestionModel.Failure.invalidInput:
                    refinementError = "Use up to 1,024 bytes of text and the name of an installed local model."
                case LocalQuestionModel.Failure.unsupported:
                    refinementError = "Ollama could not choose a supported draft grouping."
                case LocalQuestionModel.Failure.invalidReply:
                    refinementError = "Ollama returned an invalid draft grouping."
                case LocalQuestionModel.Failure.unavailable:
                    refinementError = "Ollama is unavailable at 127.0.0.1:11434. Use Refine for offline edits."
                default:
                    refinementError = error.localizedDescription
                }
            }
        }
    }

    private func cancelModelRefinement() {
        refinementConsent = nil
        suggestedGrouping = nil
        suggestedEdit = nil
        refinementTask?.cancel()
        refinementTask = nil
    }

    private func previewGrouping(_ grouping: DraftGrouping) {
        suggestedGrouping = nil
        refinement = ""
        refinementError = nil
        guard grouping.draftsWithCustomers != draftsWithCustomers else { return }
        draftsWithCustomersOverride = grouping.draftsWithCustomers
        load(recording: grouping)
    }

    private func exportSkill() {
        guard let exportRecipe, !batchRunning else { return }
        let scope = preferenceScope
        let visit = correctionVisit
        let offer = workflowOffer
        let panel = NSSavePanel()
        panel.title = "Export Spring Cleaning Skill"
        panel.prompt = "Export"
        panel.nameFieldStringValue = request.skill?.name ?? "spring-cleaning-review"
        panel.message = "Use lowercase letters, digits and hyphens. The skill saves the reviewed draft grouping and generic instructions. File-specific edits stay with this folder."
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            do {
                let skill = try exportRecipe.named(folder.lastPathComponent)
                try skill.export(to: folder)
                exportMessage = "Exported \(skill.name)/SKILL.md."
                if let scope, let offer, offer.draftsWithCustomers == exportRecipe.draftsWithCustomers {
                    groupingPreferences.dismissWorkflowSuggestion(offer, in: scope, visit: visit)
                    refreshSuggestions()
                }
            } catch {
                exportMessage = error.localizedDescription
            }
        }
    }

    private var hasProposedChanges: Bool {
        guard let report else { return false }
        let projection = draft.project(root: request.root, report: report)
        return !projection.blocked && (!projection.moves.isEmpty || !projection.tags.isEmpty || !projection.creatableFolders.isEmpty)
    }

    private func reviewChanges() {
        guard let report, let plan = report.plan, approvalPipe != nil else { return }
        let projection = draft.project(root: request.root, report: report)
        guard !projection.blocked, !projection.moves.isEmpty || !projection.tags.isEmpty || !projection.creatableFolders.isEmpty else { return }
        cancelModelRefinement()
        approval = CleaningApproval(id: reviewID, root: plan.rootDisplay, moves: projection.moves, tags: projection.tags,
                                    folders: projection.creatableFolders, revisedMoves: projection.revisedMoves, draftRevision: draftRevision)
    }

    private func reviewArchive(_ source: CleaningPreviewSource, at index: Int) {
        cancelModelRefinement()
        let id = reviewID
        archiveMessage = nil
        checkingArchiveSource = true
        Task { @MainActor in
            defer { checkingArchiveSource = false }
            let result = await Task.detached(priority: .userInitiated) {
                Result { try source.archiveSelection() }
            }.value
            guard id == reviewID, selected == index, approval == nil, !batchRunning else { return }
            switch result {
            case .success(let selection):
                archiveRequest = ColdStorageRequest(source: request.root, names: [selection.path], reviewedFile: selection.review)
            case .failure:
                archiveMessage = "The original is unavailable. Review the folder again before opening Cold Storage."
            }
        }
    }

    private func approvalSheetClosed() {
        if !batchRunning, checkingDestinations || destinationPreview != nil { load() }
    }

    private func reviewDestinations(_ review: CleaningApproval, edits: CleaningDestinationRequest) {
        let eligible = Set(review.moves.map(\.id))
        let folders = Set(review.folders.map(CleaningDraft.pathID))
        guard review.id == reviewID, review.draftRevision == draftRevision, !batchRunning, !checkingDestinations, destinationPreview == nil,
              (1...100).contains(edits.moves.count + edits.folders.count),
              edits.moves.allSatisfy({ eligible.contains($0.id) }),
              edits.folders.allSatisfy({ folders.contains(CleaningDraft.pathID($0)) }),
              let pipe = approvalPipe else { return }
        do {
            try pipe.fileHandleForWriting.write(contentsOf: edits.message())
            checkingDestinations = true
        } catch {
            cancelReview()
            batchMessage = error.localizedDescription
        }
    }

    private func apply(_ review: CleaningApproval, selection: CleaningSelection) {
        guard review.id == reviewID, review.draftRevision == draftRevision, !batchRunning, !checkingDestinations,
              let pipe = approvalPipe else { return }
        if let destinationPreview {
            let checked = destinationPreview.selection
            guard selection.reviewID == checked.reviewID, selection.selected == checked.selected,
                  selection.destinations?.map(CleaningDraft.pathID) == checked.destinations?.map(CleaningDraft.pathID),
                  selection.folders?.map(CleaningDraft.pathID) == checked.folders?.map(CleaningDraft.pathID) else { return }
        } else if !review.revisedMoves.isDisjoint(with: selection.selected) {
            return
        }
        do {
            let data = try JSONEncoder().encode(selection)
            try pipe.fileHandleForWriting.write(contentsOf: data)
            try pipe.fileHandleForWriting.close()
            approvalPipe = nil
            batchRunning = true
            batchMessage = nil
        } catch {
            cancelReview()
            batchMessage = error.localizedDescription
        }
    }

    private func stopBatch() {
        cancelReview()
        report = nil
        exportRecipe = nil
        batchRunning = false
        batchMessage = "Batch stopped. Inspect its outcomes in Spring Cleaning History."
        onChange()
    }

    private func cancelReview() {
        cancelModelRefinement()
        if let pipe = approvalPipe { try? pipe.fileHandleForWriting.close() }
        approvalPipe = nil
        approval = nil
        checkingDestinations = false
        destinationPreview = nil
        worker.cancel()
        reviewID = UUID()
    }

    private func load() { load(recording: nil) }

    private func load(recording grouping: DraftGrouping?) {
        guard !batchRunning, request.skill == nil || folderApproved else { return }
        cancelReview()
        let id = reviewID
        proposedFolder = []
        draftError = nil
        approvalExpired = false
        batchMessage = nil
        loading = true
        report = nil
        exportRecipe = nil
        error = nil
        refinementError = nil
        selected = nil
        previewedEntry = nil
        input = nil
        exportMessage = nil

        if request.skill != nil {
            runReview(id: id, recording: nil)
            return
        }
        let root = request.root
        Task { @MainActor in
            let scope = await Task.detached(priority: .userInitiated) {
                SpringCleaningPreferences.canonicalScope(for: root)
            }.value
            guard id == reviewID else { return }
            preferenceScope = scope
            savedGrouping = scope.flatMap { groupingPreferences.preference(for: $0) }
            runReview(id: id, recording: grouping)
        }
    }

    private func runReview(id: UUID, recording grouping: DraftGrouping?) {
        let storage = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("PairFinder").path
        let reviewedGrouping: DraftGrouping = draftsWithCustomers ? .customer : .together
        let recipe = SpringCleaningSkill.Recipe(draftsWithCustomers: reviewedGrouping.draftsWithCustomers)
        guard var arguments = request.reviewArguments(
            folderApproved: folderApproved, draftsWithCustomers: recipe.draftsWithCustomers,
            exclusions: exclusions, purposeStorage: storage
        ) else { return }
        let pipe: Pipe?
        if request.skill == nil, let journal = CleaningCommands.journal {
            arguments.append(contentsOf: ["--native-review", journal].map { Data($0.utf8) })
            pipe = Pipe()
        } else { pipe = nil }
        output = Data()
        approvalPipe = pipe
        let executable = request.skill != nil ? CleaningCommands.builtInExecutable : CleaningCommands.executable
        worker.submit(executable: executable, arguments: arguments, input: pipe, onData: { data in
            guard id == reviewID else { return }
            output.append(data)
            if report == nil, !batchRunning, let end = output.firstIndex(of: 10) {
                do {
                    let reviewed = try CleaningCommands.decode(CleaningReport.self, from: Data(output[..<end]))
                    report = reviewed
                    exportRecipe = recipe
                    output.removeSubrange(...end)
                    loading = false
                    if request.skill == nil, let scope = preferenceScope, grouping != nil || reviewed.plan != nil {
                        groupingPreferences.observe(reviewedGrouping, in: scope, visit: correctionVisit, isCorrection: grouping != nil)
                    }
                    refreshSuggestions()
                    onReview()
                } catch {
                    cancelReview()
                    loading = false
                    self.error = "Unable to review this folder. \(error.localizedDescription)"
                }
            } else if checkingDestinations, let end = output.firstIndex(of: 10) {
                do {
                    destinationPreview = try CleaningCommands.decode(CleaningDestinationPreview.self, from: Data(output[..<end]))
                    output.removeSubrange(...end)
                    checkingDestinations = false
                } catch {
                    cancelReview()
                    self.error = "Unable to review the edited changes. \(error.localizedDescription)"
                }
            }
        }) { result in
            guard id == reviewID else { return }
            let applying = batchRunning
            let checkingEdits = checkingDestinations
            loading = false
            batchRunning = false
            approval = nil
            checkingDestinations = false
            destinationPreview = nil
            if let pipe = approvalPipe { try? pipe.fileHandleForWriting.close() }
            approvalPipe = nil
            do {
                _ = try result.get()
                approvalExpired = !applying && hasProposedChanges
                if applying {
                    report = nil
                    exportRecipe = nil
                    onChange()
                    if output.isEmpty {
                        batchMessage = "Approval expired. Review the folder again to apply changes."
                    } else {
                        let batch = try CleaningCommands.decode(CleaningBatch.self, from: output)
                        exportRecipe = recipe.afterApplying(batch)
                        draft.completed(batch)
                        draftRevision = UUID()
                        batchMessage = batch.summary + ". Inspect individual steps in Spring Cleaning History."
                    }
                }
            } catch {
                if applying {
                    report = nil
                    exportRecipe = nil
                    onChange()
                    batchMessage = "Inspect Spring Cleaning History for completed steps. \(error.localizedDescription)"
                } else if checkingEdits {
                    batchMessage = "\(error.localizedDescription) Review the folder to make another change."
                } else {
                    self.error = "Unable to review this folder. \(error.localizedDescription)"
                }
            }
        }
    }
}

private struct SpringCleaningPreferencesSheet: View {
    let preferences: SpringCleaningPreferences
    @Environment(\.dismiss) private var dismiss
    @State private var saved: [SpringCleaningPreferences.Preference] = []
    @State private var offersEnabled = true
    @State private var workflowOffersEnabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Spring Cleaning Preferences").font(.headline)
            Toggle("Offer to remember repeated grouping corrections", isOn: $offersEnabled)
                .onChange(of: offersEnabled) { enabled in preferences.offersEnabled = enabled }
            Toggle("Suggest saving recurring reviews as skills", isOn: $workflowOffersEnabled)
                .onChange(of: workflowOffersEnabled) { enabled in preferences.workflowOffersEnabled = enabled }
            Button("Reset Suggestions") { preferences.resetSuggestions() }
                .help("Clear past corrections and dismissals while keeping remembered groupings.")
            if saved.isEmpty {
                Text("No remembered draft groupings.").foregroundStyle(.secondary)
            } else {
                List(saved) { preference in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: preference.path).textSelection(.enabled)
                        HStack {
                            Picker("Draft grouping for \(preference.path)", selection: Binding(
                                get: { preference.grouping },
                                set: {
                                    preferences.edit($0, at: preference.folder)
                                    saved = preferences.saved
                                }
                            )) {
                                ForEach(DraftGrouping.allCases, id: \.self) { grouping in
                                    Text(grouping.label).tag(grouping)
                                }
                            }.labelsHidden()
                            Button("Forget") {
                                preferences.forget(at: preference.folder)
                                saved = preferences.saved
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Forget draft grouping for \(preference.path)")
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 550, height: 320)
        .onAppear {
            saved = preferences.saved
            offersEnabled = preferences.offersEnabled
            workflowOffersEnabled = preferences.workflowOffersEnabled
        }
    }
}

private struct CleaningDraftEditor: View {
    struct Request: Identifiable {
        let id = UUID()
        let title: String
        let folder: String
        let name: String
        let isFolder: Bool
        let save: ([String], String) -> Void
    }

    let request: Request
    @Environment(\.dismiss) private var dismiss
    @State private var folder: String
    @State private var name: String

    init(request: Request) {
        self.request = request
        _folder = State(initialValue: request.folder)
        _name = State(initialValue: request.name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.title).font(.headline)
            TextField("Parent folders", text: $folder)
            TextField(request.isFolder ? "Folder name" : "Filename", text: $name)
            Text("Use / between parent folders. Leave the field empty to use the review folder.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Edit") {
                    request.save(folder.isEmpty ? [] : folder.components(separatedBy: "/"), name)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(name.isEmpty)
            }
        }.padding(16).frame(width: 420)
    }
}

private struct CleaningTree: View {
    private struct Row: Identifiable {
        enum ID: Hashable { case folder([Data]), entry(Int) }
        let id: ID
        let path: [String]
        let directory: Bool
        let entry: Int?
        let canDrop: Bool

        var name: String { path.last ?? "" }
    }

    let title: String
    let entries: [CleaningReport.Entry]
    let projection: CleaningDraft.Projection?
    @Binding var selected: Int?
    let folder: Binding<[String]>?
    var dragToken: String? = nil
    var onMove: ((String, [String]) -> Bool)? = nil
    var onEditFolder: (([String]) -> Void)? = nil
    @State private var originalFolder: [String] = []
    @State private var expanded = Set<[Data]>()

    // Files keep their original row identity even when two proposed paths conflict.
    private var rows: [Row] {
        var children: [[Data]: [Row.ID: Row]] = [:]
        func add(_ path: [String], directory: Bool, entry: Int?, canDrop: Bool) {
            guard !path.isEmpty else { return }
            let bytes = CleaningDraft.pathID(path)
            for depth in 1..<path.count {
                let parent = Array(bytes.prefix(depth - 1))
                let id = Row.ID.folder(Array(bytes.prefix(depth)))
                if children[parent]?[id] == nil {
                    children[parent, default: [:]][id] = Row(id: id, path: Array(path.prefix(depth)),
                                                             directory: true, entry: nil, canDrop: true)
                }
            }
            let id = directory ? Row.ID.folder(bytes) : Row.ID.entry(entry ?? -1)
            let parent = Array(bytes.dropLast())
            if children[parent]?[id] == nil || entry != nil {
                children[parent, default: [:]][id] = Row(id: id, path: path, directory: directory,
                                                         entry: entry, canDrop: canDrop)
            }
        }
        for (index, entry) in entries.enumerated() {
            add(projection?.destination(for: entry) ?? entry.path, directory: entry.directory, entry: index,
                canDrop: entry.status == .folder || entry.status == .missing)
        }
        for path in projection?.folders ?? [] { add(path, directory: true, entry: nil, canDrop: true) }

        func visible(_ path: [Data]) -> [Row] {
            let rows = (children[path]?.values.sorted {
                let compare = $0.name.localizedStandardCompare($1.name)
                return compare == .orderedSame ? ($0.entry ?? -1) < ($1.entry ?? -1) : compare == .orderedAscending
            } ?? [])
            return rows.flatMap { row in
                let key = CleaningDraft.pathID(row.path)
                return projection != nil && row.directory && expanded.contains(key) ? [row] + visible(key) : [row]
            }
        }
        return visible(projection == nil ? CleaningDraft.pathID(originalFolder) : [])
    }

    var body: some View {
        let editableFolders = Dictionary(uniqueKeysWithValues: (projection?.folders ?? []).enumerated().map {
            (CleaningDraft.pathID($0.element), $0.offset)
        })
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            if projection == nil {
                HStack {
                    Button {
                        originalFolder.removeLast()
                        selected = nil
                    } label: {
                        Label("Parent folder", systemImage: "chevron.up")
                    }.labelStyle(.iconOnly).disabled(originalFolder.isEmpty)
                    Text(originalFolder.isEmpty ? "Review folder" : originalFolder.joined(separator: "/"))
                        .lineLimit(1).truncationMode(.middle)
                }
            } else {
                dropTarget(path: []) {
                    Text("Review folder")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            List(rows, selection: $selected) { row in
                Group {
                    if let index = editableFolders[CleaningDraft.pathID(row.path)], row.directory,
                       let dragToken, let onEditFolder {
                        dropTarget(path: row.path, allowed: row.canDrop) {
                            label(row, editFolder: { onEditFolder(row.path) })
                                .draggable(dragToken + "/folder/\(index)")
                        }
                    } else if row.directory, row.canDrop {
                        dropTarget(path: row.path) { label(row) }
                    } else if let index = row.entry, let dragToken, projection?.destination(for: entries[index]) != nil {
                        label(row).draggable(dragToken + "/\(index)")
                    } else {
                        label(row)
                    }
                }.tag(row.entry ?? -1)
            }
            .accessibilityLabel("\(title) tree")
        }
        .onChange(of: projection?.folders ?? []) { paths in
            for path in paths where !path.isEmpty {
                for depth in 1...path.count {
                    expanded.insert(CleaningDraft.pathID(Array(path.prefix(depth))))
                }
            }
        }
        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func dropTarget<Content: View>(path: [String], allowed: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        if allowed, let onMove {
            content().dropDestination(for: String.self) { items, _ in
                guard items.count == 1, let item = items.first else { return false }
                return onMove(item, path)
            }
        } else {
            content()
        }
    }

    private func label(_ row: Row, editFolder: (() -> Void)? = nil) -> some View {
        let key = CleaningDraft.pathID(row.path)
        let isExpanded = expanded.contains(key)
        return HStack {
            if row.directory {
                Button {
                    if let folder {
                        if isExpanded {
                            expanded.remove(key)
                            folder.wrappedValue = Array(row.path.dropLast())
                        } else {
                            expanded.insert(key)
                            folder.wrappedValue = row.path
                        }
                    } else {
                        originalFolder = row.path
                    }
                    selected = nil
                } label: {
                    Label(isExpanded ? "Collapse \(row.name)" : "Open \(row.name)",
                          systemImage: isExpanded ? "chevron.down" : "chevron.right")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
            }
            Image(systemName: row.directory ? "folder" : "doc").accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.name)
                if let index = row.entry {
                    let entry = entries[index]
                    if projection?.conflictedSources.contains(entry.pathBytes) == true {
                        Text("Needs review").font(.caption).foregroundStyle(.red)
                    } else if projection?.kept.contains(entry.pathBytes) == true {
                        Text("Keep in place").font(.caption).foregroundStyle(.secondary)
                    } else if projection?.edited.contains(entry.pathBytes) == true, projection?.destination(for: entry) != nil {
                        Text("From \(entry.path.joined(separator: "/"))").font(.caption).foregroundStyle(.secondary)
                    } else if entry.status != .folder {
                        Text(entry.status.label).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 4)
            if let editFolder {
                Button(action: editFolder) {
                    Label("Edit Proposed Folder", systemImage: "pencil")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.borderless)
                .help("Rename or move \(row.name)")
                .accessibilityLabel("Edit proposed folder \(row.name)")
            }
        }
        .padding(.leading, projection == nil ? 0 : CGFloat(max(0, row.path.count - 1)) * 12)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
    }
}

private struct CleaningContentPreview: View {
    let source: CleaningPreviewSource
    @State private var url: URL?
    @State private var error: String?

    var body: some View {
        Group {
            if let url {
                QuickLookView(url: url, style: .compact)
            } else if let error {
                Text(error).foregroundStyle(.secondary)
            } else {
                ProgressView("Loading original preview…").controlSize(.small)
            }
        }
        .task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try source.inspect() }
            }.value
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let original): url = original
            case .failure(let failure): error = failure.localizedDescription
            }
        }
    }
}
