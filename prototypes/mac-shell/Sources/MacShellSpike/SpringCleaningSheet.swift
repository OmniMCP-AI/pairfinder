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
    @Environment(\.dismiss) private var dismiss
    @FocusState private var input: Input?
    @State private var report: CleaningReport?
    @State private var error: String?
    @State private var loading = false
    @State private var exclusions = ""
    @State private var refinement = ""
    @State private var refinementError: String?
    @State private var draftsWithCustomersOverride: Bool?
    @State private var correctionVisit = UUID()
    @State private var preferenceScope: Data?
    @State private var savedGrouping: SpringCleaningPreferences.Preference?
    @State private var groupingOffer: DraftGrouping?
    @State private var workflowOffer: DraftGrouping?
    @State private var groupingPreferencesOpen = false
    @State private var cleanupAdviceOpen = false
    @State private var folderApproved = false
    @State private var exportMessage: String?
    @State private var editingPurpose = false
    @State private var selected: Int?
    @State private var previewedEntry: Int?
    @State private var archiveRequest: ColdStorageRequest?
    @State private var localRecoveryFolder: Data?
    @State private var checkingArchiveSource = false
    @State private var archiveMessage: String?
    @State private var keptInPlace = Set<[Data]>()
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
                TextField("Exclude relative paths (one per line)", text: $exclusions, axis: .vertical)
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
                    TextField("Try “Keep drafts under each customer”", text: $refinement)
                        .focused($input, equals: .refinement)
                        .onSubmit(refine)
                    Button("Refine", action: refine).disabled(refinement.isEmpty)
                }
                if let refinementError { Text(refinementError).foregroundStyle(.secondary) }
                groupingPreference
                workflowSuggestion
                if let reason = report.plan?.unavailable { Text(reason).foregroundStyle(.secondary) }
                if let entry = selectedEntry, let skip = report.plan?.skipped.first(where: {
                    $0.source.map { Data($0.utf8) } == entry.pathBytes
                }) {
                    Text(skip.reason).foregroundStyle(.secondary)
                }
                if approvalExpired { Text("This review expired. Review the folder again to apply changes.").foregroundStyle(.secondary) }
                Text(summary(report)).foregroundStyle(.secondary)
                HSplitView {
                    CleaningTree(title: "Original", showProposal: false, entries: report.entries, keptInPlace: keptInPlace, selected: $selected)
                    CleaningTree(title: "Proposed", showProposal: true, entries: report.entries, keptInPlace: keptInPlace, selected: $selected)
                    if previewOpen, let selected, let entry = selectedEntry {
                        VStack(alignment: .leading, spacing: 8) {
                            preview(entry)
                            if let source = report.previewSource(root: request.root, entryAt: selected) {
                                CleaningContentPreview(source: source)
                            }
                        }
                        .frame(minWidth: 280, idealWidth: 340, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                }
                if let entry = selectedEntry {
                    HStack {
                        if entry.proposed != nil {
                            Toggle("Keep selected file in place", isOn: keepBinding(for: entry))
                        }
                        if let move = eligibleMoves.first(where: { $0.source.map { Data($0.utf8) } == entry.pathBytes }) {
                            Button("Edit Destination…") { reviewChanges(editMoveID: move.id) }
                                .disabled(approvalPipe == nil)
                        }
                        if request.skill == nil, let selected,
                           let source = report.archiveSource(root: request.root, entryAt: selected) {
                            Button("Review in Cold Storage…") { reviewArchive(source, at: selected) }
                                .disabled(checkingArchiveSource)
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if let archiveMessage { Text(archiveMessage).foregroundStyle(.secondary) }
            if let exportMessage { Text(exportMessage).foregroundStyle(.secondary) }
            if let batchMessage { Text(batchMessage).textSelection(.enabled) }
            HStack {
                Button("Export Skill…", action: exportSkill)
                    .disabled(report == nil)
                if request.skill == nil {
                    Button("Folder Memory…") { editingPurpose = true }
                        .disabled(batchRunning || loading || request.folder == nil)
                    Button("Spring Cleaning Preferences…") { groupingPreferencesOpen = true }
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
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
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
        .onChange(of: exclusions) { _ in
            cancelReview()
            loading = false
            report = nil
            selected = nil
            error = nil
        }
        .interactiveDismissDisabled(batchRunning)
        .onDisappear { cancelReview() }
        .sheet(item: $approval, onDismiss: approvalSheetClosed) { review in
            CleaningPlanSheet(review: review, destinationPreview: $destinationPreview, checkingDestinations: $checkingDestinations,
                reviewDestinations: { moves in reviewDestinations(review, moves: moves) },
                apply: { selection in apply(review, selection: selection) }
            )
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
        return report.entries.filter { entry in
            guard entry.cleanupEligible == true, [.preserve, .archiveCandidate, .uncertain].contains(entry.status),
                  !entry.path.contains(where: { $0.hasPrefix(".") || $0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }),
                  !skipped.contains(CleanupAdvice.pathID(entry.path)) else { return false }
            return !keptInPlace.contains(entry.pathBytes)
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
                    Button("Review and Remember…") { editingPurpose = true }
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
        let grouping: DraftGrouping
        switch instruction {
        case "keep drafts under each customer":
            grouping = .customer
        case "group drafts together":
            grouping = .together
        default:
            refinementError = "Try “Keep drafts under each customer” or “Group drafts together”."
            return
        }
        refinement = ""
        refinementError = nil
        guard grouping.draftsWithCustomers != draftsWithCustomers else { return }
        draftsWithCustomersOverride = grouping.draftsWithCustomers
        load(recording: grouping)
    }

    private func exportSkill() {
        let draftsWithCustomers = draftsWithCustomers
        let scope = preferenceScope
        let visit = correctionVisit
        let offer = workflowOffer
        let panel = NSSavePanel()
        panel.title = "Export Spring Cleaning Skill"
        panel.prompt = "Export"
        panel.nameFieldStringValue = request.skill?.name ?? "spring-cleaning-review"
        panel.message = "Choose a shareable folder name with lowercase letters, digits and hyphens. PairFinder saves only the draft grouping and generic instructions."
        panel.begin { response in
            guard response == .OK, let folder = panel.url else { return }
            do {
                let skill = try SpringCleaningSkill(name: folder.lastPathComponent, draftsWithCustomers: draftsWithCustomers)
                try skill.export(to: folder)
                exportMessage = "Exported \(skill.name)/SKILL.md."
                if let scope, let offer, offer.draftsWithCustomers == draftsWithCustomers {
                    groupingPreferences.dismissWorkflowSuggestion(offer, in: scope, visit: visit)
                    refreshSuggestions()
                }
            } catch {
                exportMessage = error.localizedDescription
            }
        }
    }

    private var eligibleMoves: [CleaningPlan.Move] {
        report?.plan?.moves.filter { !keptInPlace.contains($0.source.map { Data($0.utf8) }) } ?? []
    }

    private var eligibleTags: [CleaningPlan.Tag] {
        report?.plan?.tags ?? []
    }

    private var hasProposedChanges: Bool { !eligibleMoves.isEmpty || !eligibleTags.isEmpty }

    private func reviewChanges(editMoveID: Int? = nil) {
        guard let plan = report?.plan, approvalPipe != nil, hasProposedChanges else { return }
        approval = CleaningApproval(id: reviewID, root: plan.rootDisplay, moves: eligibleMoves, tags: eligibleTags, editMoveID: editMoveID)
    }

    private func reviewArchive(_ source: CleaningPreviewSource, at index: Int) {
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

    private func reviewDestinations(_ review: CleaningApproval, moves: [CleaningDestinationRequest.Move]) {
        let eligible = Set(review.moves.map(\.id))
        guard review.id == reviewID, !batchRunning, !checkingDestinations, destinationPreview == nil,
              !moves.isEmpty, moves.count <= 100, moves.allSatisfy({ eligible.contains($0.id) }),
              let pipe = approvalPipe else { return }
        do {
            let request = CleaningDestinationRequest(moves: moves)
            try pipe.fileHandleForWriting.write(contentsOf: request.message())
            checkingDestinations = true
        } catch {
            cancelReview()
            batchMessage = error.localizedDescription
        }
    }

    private func apply(_ review: CleaningApproval, selection: CleaningSelection) {
        guard review.id == reviewID, !batchRunning, !checkingDestinations, let pipe = approvalPipe else { return }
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
        batchRunning = false
        batchMessage = "Batch stopped. Inspect its outcomes in Spring Cleaning History."
        onChange()
    }

    private func cancelReview() {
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
        approvalExpired = false
        batchMessage = nil
        loading = true
        report = nil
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
        guard var arguments = request.reviewArguments(
            folderApproved: folderApproved, draftsWithCustomers: draftsWithCustomers,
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
                    report = try CleaningCommands.decode(CleaningReport.self, from: Data(output[..<end]))
                    output.removeSubrange(...end)
                    loading = false
                    if let scope = preferenceScope, let grouping {
                        groupingPreferences.observe(grouping, in: scope, visit: correctionVisit)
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
                    self.error = "Unable to review the edited destinations. \(error.localizedDescription)"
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
                    onChange()
                    if output.isEmpty {
                        batchMessage = "Approval expired. Review the folder again to apply changes."
                    } else {
                        let batch = try CleaningCommands.decode(CleaningBatch.self, from: output)
                        batchMessage = batch.summary + ". Inspect individual steps in Spring Cleaning History."
                    }
                }
            } catch {
                if applying {
                    report = nil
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
        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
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
