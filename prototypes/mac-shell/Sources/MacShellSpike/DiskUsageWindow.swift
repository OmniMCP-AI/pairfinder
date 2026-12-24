import Foundation
import PaneNavigation
import SwiftUI

struct DiskUsageRequest: Codable, Hashable {
    let root: Data
}

private struct DiskUsageEntry: Decodable, Identifiable {
    let name: Data
    let kind: Kind
    let totals: DiskUsageTotals
    let complete: Bool

    enum Kind: String, Decodable {
        case directory, file, symlink, other, unavailable

        var icon: String {
            switch self {
            case .directory: "folder"
            case .file: "doc"
            case .symlink: "arrow.turn.up.right"
            case .other: "questionmark"
            case .unavailable: "exclamationmark.circle"
            }
        }
    }

    enum CodingKeys: String, CodingKey { case name, kind, totals, complete }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        name = Data(try values.decode([UInt8].self, forKey: .name))
        kind = try values.decode(Kind.self, forKey: .kind)
        totals = try values.decode(DiskUsageTotals.self, forKey: .totals)
        complete = try values.decode(Bool.self, forKey: .complete)
    }

    var id: Data { name }
    var title: String { diskUsagePath(name) }
}

private struct DiskUsageGap: Decodable {
    let path: [UInt8]
    let message: String
}

private enum DiskUsageEvent: Decodable {
    case progress(DiskUsageTotals)
    case entry(EntryUpdate)
    case gap(DiskUsageGap)
    case finished(DiskUsageSummary)

    struct EntryUpdate: Decodable {
        let entry: DiskUsageEntry
        let totals: DiskUsageTotals
    }

    private enum Kind: String, Decodable { case progress, entry, gap, finished }
    private enum CodingKeys: String, CodingKey { case type, data }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .type) {
        case .progress: self = .progress(try values.decode(DiskUsageTotals.self, forKey: .data))
        case .entry: self = .entry(try values.decode(EntryUpdate.self, forKey: .data))
        case .gap: self = .gap(try values.decode(DiskUsageGap.self, forKey: .data))
        case .finished: self = .finished(try values.decode(DiskUsageSummary.self, forKey: .data))
        }
    }
}

private enum DiskUsageMetric: String, CaseIterable, Identifiable {
    case allocated = "Allocated", logical = "Logical"
    var id: Self { self }

    func bytes(_ totals: DiskUsageTotals) -> UInt64 {
        self == .allocated ? totals.allocatedBytes : totals.logicalBytes
    }
}

private struct DiskUsageFrame {
    enum Phase: String {
        case scanning = "Scanning · partial subtotal"
        case complete = "Scan complete"
        case partial = "Scan incomplete · partial subtotal"
        case stopped = "Scan stopped · partial subtotal"
    }

    let components: [Data]
    var phase: Phase = .scanning
    var totals = DiskUsageTotals()
    var entries: [Data: DiskUsageEntry] = [:]
    var gaps: [DiskUsageGap] = []
    var error: String?
    var summary: DiskUsageSummary?
    var historyRevision = 0
    var historyObservation: DiskUsageHistory.Observation?
    var unableToRemember = false
}

@MainActor
private final class DiskUsageModel: ObservableObject {
    let root: Data
    @Published private(set) var frame = DiskUsageFrame(components: [])
    @Published private(set) var rows: [DiskUsageEntry] = []
    @Published private(set) var waiting = false
    @Published var metric: DiskUsageMetric = .allocated { didSet { render() } }

    var canGoBack: Bool { !parents.isEmpty }
    var isScanning: Bool { frame.phase == .scanning }
    var isRoot: Bool { frame.components.isEmpty }
    var localIdentity: (device: UInt64, inode: UInt64)? { current.summary?.localIdentity }
    var path: String {
        frame.components.reduce(diskUsagePath(root)) { prefix, component in
            let separator = prefix.hasSuffix("/") ? "" : "/"
            return prefix + separator + diskUsagePath(component)
        }
    }

    private let worker = ListingWorker()
    private let decoder = JSONDecoder()
    private var current = DiskUsageFrame(components: [])
    private var parents: [DiskUsageFrame] = []
    private var buffer = Data()
    private var generation = 0
    private var redraw = 0
    private var renderTask: Task<Void, Never>?
    private var pendingRender: Task<Void, Never>?
    private var started = false

    init(root: Data) {
        self.root = root
        decoder.keyDecodingStrategy = .convertFromSnakeCase
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        start(at: [])
    }

    func scanAgain() { start(at: current.components) }

    func scanAndRemember() { start(at: [], remember: true) }

    func drill(into entry: DiskUsageEntry) {
        guard entry.kind == .directory else { return }
        if current.phase == .scanning { stop() }
        parents.append(current)
        start(at: current.components + [entry.name])
    }

    func back() {
        guard let parent = parents.popLast() else { return }
        invalidate()
        current = parent
        rows = []
        render()
    }

    func stop() {
        guard current.phase == .scanning else { return }
        invalidate()
        current.phase = .stopped
        render()
    }

    func close() { invalidate() }

    private func invalidate() {
        generation += 1
        redraw += 1
        worker.cancel()
        waiting = false
        buffer.removeAll()
        pendingRender?.cancel()
        pendingRender = nil
        renderTask?.cancel()
    }

    private func start(at components: [Data], remember: Bool = false) {
        invalidate()
        let request = generation
        let startedAt = Date()
        current = DiskUsageFrame(components: components)
        current.historyRevision = DiskUsageHistory.shared.revision
        rows = []
        frame = current
        let executable = AdapterLocator.executable("pairfinder-disk-usage", override: "PAIRFINDER_DISK_USAGE")
        waiting = worker.submit(executable: executable, arguments: [root] + components, onStart: { [weak self] in
            guard let self, self.generation == request else { return }
            self.waiting = false
        }, onData: { [weak self] chunk in
            guard let self, self.generation == request else { return }
            self.receive(chunk)
        }) { [weak self] result in
            guard let self, self.generation == request else { return }
            self.finish(result, remember: remember, startedAt: startedAt)
        }
    }

    private func receive(_ chunk: Data) {
        buffer.append(chunk)
        do {
            while let end = buffer.firstIndex(of: 10) {
                let event = try decoder.decode(DiskUsageEvent.self, from: buffer[..<end])
                buffer.removeSubrange(...end)
                switch event {
                case .entry(let update):
                    current.entries[update.entry.id] = update.entry
                    current.totals = update.totals
                case .progress(let totals): current.totals = totals
                case .gap(let gap): current.gaps.append(gap)
                case .finished(let summary):
                    current.summary = summary
                    current.totals = summary.totals
                }
            }
        } catch {
            invalidate()
            current.error = "The scan worker sent unreadable results."
            current.phase = .partial
            render()
            return
        }

        if pendingRender == nil {
            pendingRender = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, let self else { return }
                self.pendingRender = nil
                self.render()
            }
        }
    }

    private func finish(_ result: Result<Data, Error>, remember: Bool, startedAt: Date) {
        waiting = false
        pendingRender?.cancel()
        pendingRender = nil
        switch result {
        case .failure(let error):
            current.error = error.localizedDescription
            current.phase = .partial
        case .success:
            guard buffer.isEmpty, let summary = current.summary else {
                current.error = "The scan ended before reporting its final totals."
                current.phase = .partial
                render()
                return
            }
            switch summary.status {
            case .complete: current.phase = .complete
            case .partial: current.phase = .partial
            case .cancelled: current.phase = .stopped
            }
            if current.components.isEmpty, current.gaps.isEmpty {
                let history = DiskUsageHistory.shared
                current.historyObservation = history.observe(summary, remember: remember, startedAt: startedAt,
                                                             revision: current.historyRevision)
            }
        }
        current.unableToRemember = remember && current.historyObservation == nil
        render()
    }

    private func render() {
        // Publish only metadata here. Keeping the entry map out of the displayed
        // frame avoids copying it again on every streamed change.
        frame = DiskUsageFrame(components: current.components, phase: current.phase,
                               totals: current.totals, gaps: current.gaps, error: current.error,
                               historyRevision: current.historyRevision, historyObservation: current.historyObservation,
                               unableToRemember: current.unableToRemember)
        renderTask?.cancel()
        redraw += 1
        let revision = redraw
        let entries = current.entries
        let metric = metric
        renderTask = Task.detached(priority: .utility) { [weak self] in
            let sorted = try? entries.values.sorted { first, second in
                try Task.checkCancellation()
                let firstSize = metric.bytes(first.totals)
                let secondSize = metric.bytes(second.totals)
                if firstSize != secondSize { return firstSize > secondSize }
                return first.name.lexicographicallyPrecedes(second.name)
            }
            guard !Task.isCancelled, let sorted else { return }
            await self?.show(sorted, revision: revision)
        }
    }

    private func show(_ sorted: [DiskUsageEntry], revision: Int) {
        guard redraw == revision else { return }
        rows = sorted
    }
}

@MainActor
struct DiskUsageWindow: View {
    @StateObject private var model: DiskUsageModel
    @ObservedObject private var history = DiskUsageHistory.shared
    @EnvironmentObject private var space: SpaceModel
    @State private var showList = false
    @State private var selection: DiskUsageEntry?
    @State private var growthReview: GrowthReview?
    @State private var reviewWorker = ListingWorker()

    private struct GrowthReview: Identifiable {
        let request: SpringCleaningRequest
        let evidence: CleanupFolderGrowth

        var id: UUID { request.id }
    }

    init(request: DiskUsageRequest) {
        _model = StateObject(wrappedValue: DiskUsageModel(root: request.root))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    selection = nil
                    model.back()
                } label: {
                    Label("Back", systemImage: "chevron.left")
                }
                .disabled(!model.canGoBack)
                Text(model.path)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(model.path)
                    .textSelection(.enabled)
                Spacer()
                if model.isScanning {
                    Button("Stop", action: model.stop)
                } else {
                    Button("Scan Again") {
                        selection = nil
                        model.scanAgain()
                    }
                }
            }

            HStack(spacing: 16) {
                if model.isScanning { ProgressView().controlSize(.small) }
                Text(model.waiting ? "Waiting for previous scan…" : model.frame.phase.rawValue)
                Spacer()
                Text("\(diskUsageSize(model.frame.totals.allocatedBytes)) allocated")
                Text("\(diskUsageSize(model.frame.totals.logicalBytes)) logical")
            }
            .font(.callout.monospacedDigit())
            Text("\(model.frame.totals.entries.formatted()) entries visited · \(model.frame.totals.files.formatted()) unique regular files")
                .foregroundStyle(.secondary)

            if model.isRoot { historyControls }

            if let error = model.frame.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if model.frame.totals.gaps > 0 || !model.frame.gaps.isEmpty {
                DisclosureGroup("Coverage gaps (\(max(model.frame.totals.gaps, UInt64(model.frame.gaps.count))))") {
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(model.frame.gaps.indices, id: \.self) { index in
                                let gap = model.frame.gaps[index]
                                Text("\(diskUsagePath(Data(gap.path))) · \(gap.message)")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            if model.frame.totals.gaps > model.frame.gaps.count {
                                Text("Showing the first \(model.frame.gaps.count) gaps.")
                            }
                        }
                    }
                    .frame(maxHeight: 90)
                    .textSelection(.enabled)
                }
            }

            HStack {
                Picker("Size", selection: $model.metric) {
                    ForEach(DiskUsageMetric.allCases) { metric in
                        Text(metric.rawValue).tag(metric)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 230)
                Spacer()
                Picker("View", selection: $showList) {
                    Text("Treemap").tag(false)
                    Text("List").tag(true)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 190)
            }

            if showList {
                List(model.rows) { entry in
                    Button { select(entry) } label: {
                        HStack {
                            Label(entry.title, systemImage: entry.kind.icon)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if !entry.complete { Text("Partial").foregroundStyle(.secondary) }
                            Text(diskUsageSize(model.metric.bytes(entry.totals)))
                                .monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .overlay {
                    if model.rows.isEmpty { emptyMessage }
                }
            } else {
                DiskUsageTreemap(entries: model.rows, metric: model.metric, select: select)
                    .overlay {
                        if model.rows.isEmpty { emptyMessage }
                    }
            }

            if let selection {
                Text("\(selection.title) · \(diskUsageSize(selection.totals.allocatedBytes)) allocated · \(diskUsageSize(selection.totals.logicalBytes)) logical")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Text("Regular files only. Each hard-linked file is counted at its first observed path. Symlinks are skipped.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .help("Allocated size uses filesystem-reported blocks. APFS clones and snapshots can affect actual space reclaimed.")
        }
        .padding()
        .frame(minWidth: 620, minHeight: 430)
        .onAppear(perform: model.startIfNeeded)
        .onDisappear(perform: model.close)
        .sheet(item: $growthReview) { review in
            SpringCleaningSheet(request: review.request, worker: reviewWorker, space: space,
                                folderGrowth: review.evidence, onChange: { space.sample() })
        }
    }

    private var emptyMessage: some View {
        Text(model.isScanning ? "Waiting for entries…" : "No entries inspected")
            .foregroundStyle(.secondary)
    }

    private var historyControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button("Scan & Remember") {
                    selection = nil
                    model.scanAndRemember()
                }
                .disabled(model.isScanning)
                .help("Save totals and available child-folder measurements on this Mac after a complete, stable scan.")
                Button("Clear Scan History", action: history.clear)
            }
            if model.frame.historyRevision == history.revision {
                if let observation = model.frame.historyObservation {
                    switch observation {
                    case .baselineSaved:
                        Text("Saved a baseline. Scan again after this folder changes.")
                    case .overlappingBaselineKept:
                        Text("Another window saved a baseline for this folder during this scan.")
                    case .change(let change):
                        Text("Since \(change.previousDate.formatted(date: .abbreviated, time: .shortened)) · \(changeText(change.allocated)) allocated · \(changeText(change.logical)) logical")
                            .monospacedDigit()
                            .help("Change in scanned folder totals. Allocated blocks can differ from free space on the volume.")
                        subtreeChanges(change.subtrees)
                        if case .increased = change.allocated, !model.isScanning, let identity = model.localIdentity {
                            Button("Review Folder Growth…") {
                                let evidence = CleanupFolderGrowth(change: change, device: identity.device,
                                                                   inode: identity.inode, revision: model.frame.historyRevision)
                                growthReview = GrowthReview(request: SpringCleaningRequest(root: model.root), evidence: evidence)
                            }
                            .help("Preview which files may be worth keeping or archiving. This uses the same folder as the disk usage scan.")
                        }
                    }
                } else if model.frame.unableToRemember {
                    Text("A baseline needs a complete, stable scan of the selected local folder.")
                } else if model.frame.phase == .complete, model.localIdentity != nil {
                    Text("No matching baseline for this folder and volume.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.callout)
    }

    @ViewBuilder
    private func subtreeChanges(_ changes: [DiskUsageHistory.SubtreeChange]?) -> some View {
        if let changes {
            if changes.isEmpty {
                Text("No measured changes in child folders.")
                    .foregroundStyle(.secondary)
            } else {
                DisclosureGroup("Child Folder Changes (\(changes.count))") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(changes) { change in
                                HStack {
                                    Text(diskUsagePath(change.name))
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                        .textSelection(.enabled)
                                    Spacer()
                                    Text(subtreeChangeText(change.result))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(maxHeight: 140)
                }
            }
        } else {
            Text("Child folder comparison needs two complete scans with saved child folder measurements.")
                .foregroundStyle(.secondary)
                .help("Choose Scan & Remember to capture a new baseline. Child folder measurements are available for stable local scans with up to 128 immediate subfolders.")
        }
    }

    private func subtreeChangeText(_ result: DiskUsageHistory.SubtreeChange.Result) -> String {
        switch result {
        case .change(let logical, let allocated):
            return "\(changeText(allocated)) allocated · \(changeText(logical)) logical"
        case .unavailable(let reason):
            switch reason {
            case .absentBefore: return "Missing from saved scan"
            case .absentNow: return "Missing from current scan"
            case .replaced: return "Folder identity changed"
            case .identityUnavailable: return "Folder identity unavailable"
            case .hardLinks: return "Hard links prevent a reliable comparison"
            }
        }
    }

    private func changeText(_ bytes: DiskUsageHistory.Bytes) -> String {
        switch bytes {
        case .increased(let size): "+\(diskUsageSize(size))"
        case .decreased(let size): "−\(diskUsageSize(size))"
        case .unchanged: "No change"
        }
    }

    private func select(_ entry: DiskUsageEntry) {
        if entry.kind == .directory {
            selection = nil
            model.drill(into: entry)
        } else {
            selection = entry
        }
    }
}

private struct DiskUsageTreemap: View {
    let entries: [DiskUsageEntry]
    let metric: DiskUsageMetric
    let select: (DiskUsageEntry) -> Void

    private struct Tile {
        var entry: DiskUsageEntry?
        let bytes: Double
    }

    var body: some View {
        GeometryReader { geometry in
            let tiles = makeTiles()
            if tiles.isEmpty {
                if !entries.isEmpty {
                    Text("No \(metric.rawValue.lowercased()) bytes to plot. Switch to List to inspect entries.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                let frames = layout(tiles[...], in: CGRect(origin: .zero, size: geometry.size))
                ForEach(tiles.indices, id: \.self) { index in
                    let tile = tiles[index]
                    let rectangle = frames[index]
                    let title = tile.entry?.title ?? "Other entries"
                    let color = tile.entry?.kind == .directory ? Color.accentColor : Color.secondary
                    Group {
                        if let entry = tile.entry {
                            Button { select(entry) } label: {
                                tileContent(title, rectangle: rectangle, color: color)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(title)
                            .accessibilityValue(diskUsageSize(metric.bytes(entry.totals)))
                            .help("\(title) · \(diskUsageSize(metric.bytes(entry.totals)))")
                        } else {
                            tileContent(title, rectangle: rectangle, color: color)
                                .help("Use List to see these entries")
                        }
                    }
                    .position(x: rectangle.midX, y: rectangle.midY)
                }
            }
        }
    }

    private func makeTiles() -> [Tile] {
        var tiles: [Tile] = []
        var other: Double = 0
        for entry in entries {
            let bytes = Double(metric.bytes(entry.totals))
            guard bytes > 0 else { continue }
            if tiles.count < 11 { tiles.append(Tile(entry: entry, bytes: bytes)) }
            else { other += bytes }
        }
        if other > 0 { tiles.append(Tile(entry: nil, bytes: other)) }
        return tiles
    }

    private func tileContent(_ title: String, rectangle: CGRect, color: Color) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4)
                .fill(color.opacity(0.16))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(color.opacity(0.55)))
            if rectangle.width >= 34 && rectangle.height >= 24 {
                Text(title)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .padding(5)
            }
        }
        .frame(width: rectangle.width, height: rectangle.height)
        .contentShape(Rectangle())
        .clipped()
    }

    private func layout(_ tiles: ArraySlice<Tile>, in frame: CGRect) -> [CGRect] {
        guard tiles.count > 1 else { return [frame] }
        let total = tiles.reduce(0) { $0 + $1.bytes }
        var split = tiles.startIndex
        var weight: Double = 0
        repeat {
            weight += tiles[split].bytes
            split += 1
        } while weight < total / 2 && split < tiles.endIndex - 1
        let axis: CGRectEdge = frame.width >= frame.height ? .minXEdge : .minYEdge
        let length = axis == .minXEdge ? frame.width : frame.height
        let parts = frame.divided(atDistance: length * CGFloat(weight / total), from: axis)
        return layout(tiles[..<split], in: parts.slice) + layout(tiles[split...], in: parts.remainder)
    }
}

private func diskUsagePath(_ data: Data) -> String {
    String(data: data, encoding: .utf8)
        ?? "[non-UTF-8: \(data.map { String(format: "%02x", $0) }.joined())]"
}

private func diskUsageSize(_ bytes: UInt64) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}
