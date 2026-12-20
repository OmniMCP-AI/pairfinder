import Foundation

/// Session edits use original paths and revisions. Row indices and operation IDs belong to one scan.
struct CleaningDraft {
    enum Change {
        case destination([String])
        case exclude
    }

    private struct Edit {
        let source: [String]
        let revision: CleaningReport.Entry.Revision
        let proposal: [String]?
        var change: Change
    }

    private struct Scope: Equatable {
        let root: Data
        let identity: CleaningPreviewSource.RootIdentity
    }

    private struct Snapshot {
        var scope: Scope?
        var edits: [[Data]: Edit] = [:]
        var folders: [[String]] = []
    }

    struct Projection {
        var moves: [CleaningPlan.Move] = []
        var tags: [CleaningPlan.Tag] = []
        var folders: [[String]] = []
        var creatableFolders: [[String]] = []
        var kept = Set<[Data]>()
        var edited = Set<[Data]>()
        var revisedMoves = Set<Int>()
        var messages: [String] = []
        var blocked = false
        var conflictedSources = Set<[Data]>()
        var hasConflicts = false
        fileprivate var destinations: [[Data]: [String]] = [:]

        var locationCount: Int { destinations.count }

        func destination(for entry: CleaningReport.Entry) -> [String]? { destinations[entry.pathBytes] }

        fileprivate mutating func conflict(_ message: String) {
            hasConflicts = true
            messages.append(message)
        }
    }

    private struct InvalidEdit: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private var current = Snapshot()
    private var history: [Snapshot] = []

    var canUndo: Bool { !history.isEmpty }
    var hasEdits: Bool { !current.edits.isEmpty || !current.folders.isEmpty }

    static func pathID(_ path: [String]) -> [Data] { path.map { Data($0.utf8) } }

    mutating func change(_ change: Change, entry: CleaningReport.Entry, root: Data, report: CleaningReport) throws {
        guard let revision = entry.revision, !entry.directory,
              report.entries.contains(where: { $0.pathBytes == entry.pathBytes && $0.revision == revision }) else {
            throw InvalidEdit(message: "Review the original again before editing its proposed change.")
        }
        var update = try scopedSnapshot(root: root, report: report)
        if let saved = update.edits[entry.pathBytes], saved.revision != revision {
            throw InvalidEdit(message: "Reset or undo the edit before editing the changed original.")
        }
        if case .destination(let destination) = change {
            try validate(destination)
            guard report.plan?.moves.contains(where: { Self.pathID($0.source) == entry.pathBytes }) == true else {
                throw InvalidEdit(message: "This original has no reviewed move to edit.")
            }
        }
        update.edits[entry.pathBytes] = Edit(source: entry.path, revision: revision, proposal: entry.proposed, change: change)
        save(update)
    }

    mutating func restoreSuggestion(for entry: CleaningReport.Entry) {
        guard current.edits[entry.pathBytes] != nil else { return }
        var update = current
        update.edits.removeValue(forKey: entry.pathBytes)
        save(update)
    }

    mutating func addFolder(_ path: [String], root: Data, report: CleaningReport) throws {
        try validate(path)
        var update = try scopedSnapshot(root: root, report: report)
        guard !update.folders.contains(where: { Self.pathID($0) == Self.pathID(path) }) else { return }
        update.folders.append(path)
        save(update)
    }

    mutating func relocateFolder(_ source: [String], to destination: [String], root: Data, report: CleaningReport) throws {
        try validate(destination)
        var update = try scopedSnapshot(root: root, report: report)
        let sourceID = Self.pathID(source)
        guard update.folders.contains(where: { Self.pathID($0) == sourceID }) else {
            throw InvalidEdit(message: "Select an explicitly proposed folder to edit.")
        }
        guard sourceID != Self.pathID(destination) else { return }
        let foldedSource = source.map { $0.lowercased() }
        let foldedDestination = destination.map { $0.lowercased() }
        if destination.count > source.count && foldedDestination.starts(with: foldedSource) {
            throw InvalidEdit(message: "Choose a destination outside the proposed folder.")
        }

        func relocated(_ path: [String]) -> [String]? {
            guard Self.pathID(path).starts(with: sourceID) else { return nil }
            return destination + path.dropFirst(source.count)
        }

        guard !update.folders.contains(where: {
            relocated($0) == nil && $0.map { $0.lowercased() }.starts(with: foldedDestination)
        }) else {
            throw InvalidEdit(message: "A different proposed folder already uses that destination.")
        }
        update.folders = update.folders.map { relocated($0) ?? $0 }
        for (key, var edit) in update.edits {
            guard case .destination(let path) = edit.change,
                  path.count > source.count, let target = relocated(path) else { continue }
            edit.change = .destination(target)
            update.edits[key] = edit
        }

        // Suggestions carried with the folder become explicit edits tied to the same originals.
        let entries = Dictionary(report.entries.map { ($0.pathBytes, $0) }, uniquingKeysWith: { first, _ in first })
        for move in report.plan?.moves ?? [] {
            let key = Self.pathID(move.source)
            guard update.edits[key] == nil, move.destination.count > source.count, let target = relocated(move.destination),
                  let entry = entries[key], let revision = entry.revision else { continue }
            update.edits[key] = Edit(source: entry.path, revision: revision, proposal: entry.proposed, change: .destination(target))
        }
        save(update)
    }

    mutating func undo() {
        if let previous = history.popLast() { current = previous }
    }

    mutating func reset() {
        if hasEdits { save(Snapshot()) }
    }

    mutating func completed(_ batch: CleaningBatch) {
        for step in batch.steps where step.status == .completed {
            if let move = step.action.move {
                current.edits.removeValue(forKey: Self.pathID(move.source))
            }
            if let create = step.action.create {
                current.folders.removeAll { Self.pathID($0) == Self.pathID(create.path) }
            }
        }
        history.removeAll()
    }

    func project(root: Data, report: CleaningReport) -> Projection {
        var result = Projection()
        if report.plan == nil {
            for entry in report.entries { result.destinations[entry.pathBytes] = entry.proposed }
            return result
        }
        let candidates = report.plan?.moves ?? []
        let moves = Dictionary(candidates.map { (Self.pathID($0.source), $0) }, uniquingKeysWith: { first, _ in first })
        let entries = Dictionary(report.entries.map { ($0.pathBytes, $0) }, uniquingKeysWith: { first, _ in first })
        let matchesScope = report.rootIdentity.map { current.scope == Scope(root: root, identity: $0) } == true
        var suppressed = Set<[Data]>()

        if hasEdits && !matchesScope {
            result.blocked = true
            result.conflictedSources.formUnion(current.edits.keys)
            result.conflict("The reviewed folder changed. Reset or undo your edits before reviewing these changes.")
            suppressed.formUnion(current.edits.keys)
        }
        if matchesScope {
            result.folders = current.folders
            for (key, edit) in current.edits.sorted(by: { $0.value.source.lexicographicallyPrecedes($1.value.source) }) {
                result.edited.insert(key)
                let source = edit.source.joined(separator: "/")
                guard let entry = entries[key], entry.revision == edit.revision else {
                    result.conflict("“\(source)” changed or is unavailable. Reset or undo its edit to review it again.")
                    result.conflictedSources.insert(key)
                    suppressed.insert(key)
                    continue
                }
                switch edit.change {
                case .exclude:
                    result.kept.insert(key)
                    suppressed.insert(key)
                    if let suggestion = entry.proposed, edit.proposal.map(Self.pathID) != Self.pathID(suggestion) {
                        result.messages.append("Refinement suggests “\(suggestion.joined(separator: "/"))”. Your choice keeps “\(source)” in place.")
                    }
                case .destination(let path):
                    let destination = path.joined(separator: "/")
                    guard let move = moves[key] else {
                        result.conflict("“\(source)” no longer has a reviewed move. Your destination “\(destination)” needs review.")
                        result.conflictedSources.insert(key)
                        suppressed.insert(key)
                        continue
                    }
                    result.destinations[key] = path
                    if Self.pathID(path) != Self.pathID(move.destination) {
                        result.revisedMoves.insert(move.id)
                        if edit.proposal.map(Self.pathID) != Self.pathID(move.destination) {
                            result.messages.append("Refinement suggests “\(move.destination.joined(separator: "/"))”. Your edit keeps “\(destination)”.")
                        }
                    }
                }
            }
        }

        var occupied: [[String]: CleaningReport.Entry] = [:]
        for entry in report.entries {
            occupied[entry.path.map { $0.lowercased() }] = entry
        }
        var plannedFolders: [[String]: [Data]] = [:]
        var conflictingFolders = Set<[String]>()

        func addFolder(_ path: [String]) {
            let folded = path.map { $0.lowercased() }
            let bytes = Self.pathID(path)
            let existing = occupied[folded]
            let usable = existing.map { $0.pathBytes == bytes && ($0.status == .folder || $0.status == .missing) } ?? true
            if (!usable || plannedFolders[folded].map { $0 != bytes } == true),
               conflictingFolders.insert(folded).inserted {
                result.conflict("Folder “\(path.joined(separator: "/"))” conflicts with a reviewed path.")
            }
            plannedFolders[folded] = bytes
        }

        for folder in result.folders {
            for depth in 1...folder.count { addFolder(Array(folder.prefix(depth))) }
            if let entry = entries[Self.pathID(folder)], entry.status == .folder || entry.status == .missing {
                result.conflict("Folder “\(folder.joined(separator: "/"))” already exists.")
            }
        }

        var candidatesByPath: [[String]: [CleaningPlan.Move]] = [:]
        var candidateMoves: [CleaningPlan.Move] = []
        for move in candidates {
            let key = Self.pathID(move.source)
            guard !suppressed.contains(key) else { continue }
            let path = result.destinations[key] ?? move.destination
            result.destinations[key] = path
            for depth in 1..<path.count { addFolder(Array(path.prefix(depth))) }
            let creates = (1..<path.count).map { Array(path.prefix($0)) }.filter {
                let entry = entries[Self.pathID($0)]
                return entry?.status != .folder && entry?.status != .missing
            }
            let candidate = CleaningPlan.Move(id: move.id, source: move.source, destination: path, creates: creates)
            candidatesByPath[path.map { $0.lowercased() }, default: []].append(candidate)
            candidateMoves.append(candidate)
        }

        var conflictingDestinations = Set<[String]>()
        for (path, group) in candidatesByPath {
            if occupied[path] != nil || plannedFolders[path] != nil || group.count > 1 {
                conflictingDestinations.insert(path)
                let examples = group.map { "“\($0.source.joined(separator: "/"))”" }.joined(separator: ", ")
                result.conflict("Destination “\(group[0].destination.joined(separator: "/"))” conflicts with a reviewed path for \(examples).")
                if plannedFolders[path] != nil { conflictingFolders.insert(path) }
            }
        }

        for move in candidateMoves {
            let folded = move.destination.map { $0.lowercased() }
            let parentConflict = (1..<folded.count).contains { conflictingFolders.contains(Array(folded.prefix($0))) }
            if parentConflict || conflictingDestinations.contains(folded) {
                result.conflictedSources.insert(Self.pathID(move.source))
            } else {
                result.moves.append(move)
            }
        }
        result.creatableFolders = result.folders.filter { folder in
            let folded = folder.map { $0.lowercased() }
            return entries[Self.pathID(folder)] == nil
                && !(1...folded.count).contains { conflictingFolders.contains(Array(folded.prefix($0))) }
        }
        suppressed.formUnion(result.conflictedSources)
        result.tags = (report.plan?.tags ?? []).filter { !suppressed.contains(Self.pathID($0.source)) }
        return result
    }

    private func scopedSnapshot(root: Data, report: CleaningReport) throws -> Snapshot {
        guard let identity = report.rootIdentity else {
            throw InvalidEdit(message: "Review the folder before editing its proposed tree.")
        }
        let scope = Scope(root: root, identity: identity)
        guard current.scope == nil || !hasEdits || current.scope == scope else {
            throw InvalidEdit(message: "Reset or undo the edits for the previous review folder first.")
        }
        var update = current
        update.scope = scope
        return update
    }

    private func validate(_ path: [String]) throws {
        guard !path.isEmpty, path.allSatisfy({ name in
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !name.hasPrefix(".")
                && name.utf8.count <= 255 && !name.contains(where: { "/\\:".contains($0) })
                && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        }) else {
            throw InvalidEdit(message: "Enter relative folder and file names without leading dots or unsupported characters.")
        }
    }

    private mutating func save(_ next: Snapshot) {
        history.append(current)
        current = next
    }
}
