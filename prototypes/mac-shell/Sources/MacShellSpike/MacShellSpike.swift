import AppKit
import Darwin
import SwiftUI
import PaneNavigation
import QuickLookUI
import UniformTypeIdentifiers

typealias Item = ListingRow

extension ListingRow {
    var isZIP: Bool {
        !directory && String(decoding: rawName.suffix(4), as: UTF8.self).lowercased() == ".zip"
    }

    var fileURL: URL {
        let bytes = path.map { CChar(bitPattern: $0) } + [0]
        return bytes.withUnsafeBufferPointer { buffer in
            URL(fileURLWithFileSystemRepresentation: buffer.baseAddress!, isDirectory: directory, relativeTo: nil)
        }
    }
}

private struct RecoveryRequest: Identifiable {
    let id = UUID()
    let selectedItems: [Data]
    let startingDirectory: () -> URL?
}

private final class NetworkFolderSelection: NSObject, NSOpenSavePanelDelegate {
    private let path: Data

    init(path: Data) { self.path = path }

    func matches(_ url: URL) -> Bool { MountedVolumePath.comparablePath(url.path) == path }

    func panel(_ sender: Any, validate url: URL) throws {
        guard matches(url) else {
            throw CocoaError(.fileReadUnknown, userInfo: [
                NSLocalizedDescriptionKey: "Choose the network folder shown in this pane."
            ])
        }
    }
}

final class PaneModel: ObservableObject {
    private static let initialBatchSize = 64
    private struct ListingTimeout: LocalizedError {
        var errorDescription: String? { "The folder listing stopped responding." }
    }
    private struct SMBMount {
        let saved: SavedSMBMount
        var approval: SMBFileOperationApproval?
    }

    @Published private(set) var tabState: PaneTabs
    @Published private(set) var items: [Item] = []
    @Published private var filteredItems: [Item] = []
    @Published var selection: Set<Item.ID> = [] {
        didSet { singleSelectedRow = nil }
    }
    private var singleSelectedRow: Item?
    @Published var error: String?
    @Published private(set) var listingError: String?
    @Published private(set) var stalledNetworkFolder: URL?
    @Published var loading = false
    @Published var waiting = false
    private(set) var generation = 0
    private(set) var rowOrder = 0
    private var unpublishedItems: [Item] = []
    private var viewportBatchSize = PaneModel.initialBatchSize
    private var publication: DispatchWorkItem?
    private var sorting: Task<Void, Never>?
    private var filtering: Task<Void, Never>?
    private var filterRevision = 0
    private var filterScannedRows = 0
    // A cancelled network helper can remain blocked in the kernel. Keep local listings on a separate worker.
    private var localListingWorker = ListingWorker()
    private var spareLocalListingWorker: ListingWorker?
    private var localListingTimedOut = false
    private lazy var networkListingWorker = ListingWorker()
    private var activeListingWorker: ListingWorker?
    private let listingExecutable: String
    private let listingIdleTimeout: TimeInterval
    private let listingPublishDelay: DispatchTimeInterval
    private let mountSource: (String) -> CachedMounts.Source?
    private let beforeListingLaunch: ((Data) throws -> Void)?
    private var listingIdleDeadline = DispatchTime.now()
    private var listingWatchdog: DispatchWorkItem?
    private var unmountedVolumes: [MountedVolumePath: String] = [:]
    private var smbMounts: [MountedVolumePath: SMBMount] = [:]

    var navigation: PaneNavigation { tabState.navigation }
    var filenameFilter: String {
        get { tabState.filenameFilter }
        set {
            guard newValue != tabState.filenameFilter else { return }
            tabState.filenameFilter = newValue
            filterChanged()
        }
    }
    private var filterQuery: String { filenameFilter.trimmingCharacters(in: .whitespacesAndNewlines) }
    var visibleItems: [Item] { filterQuery.isEmpty ? items : filteredItems }
    var filteringItems: Bool { !filterQuery.isEmpty && filterScannedRows < items.count }
    var selectedItem: Item? {
        guard !selection.isEmpty else { return nil }
        if selection.count == 1, let singleSelectedRow, selection.first == singleSelectedRow.id {
            return singleSelectedRow
        }
        return items.first { selection.contains($0.id) }
    }
    var selectedFile: Item? {
        guard selection.count == 1, let item = selectedItem, !item.directory else { return nil }
        return item
    }
    var selectedItems: [Item] {
        if selection.count == 1 { return selectedItem.map { [$0] } ?? [] }
        return selection.isEmpty ? [] : items.filter { selection.contains($0.id) }
    }

    @discardableResult
    func select(_ rows: [Item], generation: Int, filenameFilter: String) -> Bool {
        guard generation == self.generation, filenameFilter == self.filenameFilter else { return false }
        // The native table already has the row. Appending or sorting the listing leaves it valid.
        selection = Set(rows.map(\.id))
        singleSelectedRow = rows.count == 1 ? rows.first : nil
        return true
    }
    private var activeSMBMount: SMBMount? {
        MountedVolumePath.deepest(containing: navigation.rawPath, in: smbMounts.keys).flatMap { smbMounts[$0] }
    }
    var smbShare: SMBShareAddress? { activeSMBMount?.saved.address }

    func fileOperationEndpoint() throws -> (path: Data, approval: SMBFileOperationApproval?) {
        let path = navigation.rawPath
        guard let mount = activeSMBMount else { return (path, nil) }
        guard let approval = mount.approval else { throw SMBFileOperationApproval.MountChanged() }
        return (path, approval)
    }

    func listedDirectoryURL(for path: Data) -> URL? {
        guard !loading, listingError == nil, path == navigation.rawPath,
              path.first == 47, !path.contains(0) else { return nil }
        let bytes = path.map(CChar.init(bitPattern:)) + [0]
        return bytes.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.map { URL(fileURLWithFileSystemRepresentation: $0, isDirectory: true, relativeTo: nil) }
        }
    }

    init(path: Data, listingExecutable: String = AdapterLocator.executable("pairfinder-list", override: "PAIRFINDER_LIST"),
         listingIdleTimeout: TimeInterval = 10, startsListing: Bool = true,
         listingPublishDelay: DispatchTimeInterval = .milliseconds(150),
         mountSource: @escaping (String) -> CachedMounts.Source? = CachedMounts.source(at:),
         beforeListingLaunch: ((Data) throws -> Void)? = nil) {
        self.listingExecutable = listingExecutable
        self.listingIdleTimeout = listingIdleTimeout
        self.listingPublishDelay = listingPublishDelay
        self.mountSource = mountSource
        self.beforeListingLaunch = beforeListingLaunch
        tabState = PaneTabs(navigation: PaneNavigation(rawPath: path))
        if startsListing { reload() }
    }
    func open(_ path: String) { tabState.navigation.open(path); reload() }
    func openSMBMount(_ path: String, address: SMBShareAddress) {
        guard let saved = SavedSMBMount(address: address, path: path,
                                        fingerprint: mountSource(path)?.smbFingerprint) else { return }
        unmountedVolumes.removeValue(forKey: saved.volume)
        smbMounts[saved.volume]?.approval?.invalidate()
        smbMounts[saved.volume] = SMBMount(saved: saved, approval: smbApproval(for: saved))
        tabState.rememberSMBMount(saved)
        open(path)
    }

    private func smbApproval(for mount: SavedSMBMount) -> SMBFileOperationApproval? {
        mount.fingerprint.map { expected in
            SMBFileOperationApproval { [mountSource] in mountSource(mount.path)?.smbFingerprint == expected }
        }
    }

    private func matchesCachedSource(_ mount: SavedSMBMount) -> Bool {
        guard let expected = mount.fingerprint else { return false }
        return mountSource(mount.path)?.smbFingerprint == expected
    }

    private func unverifiedSMBMessage(_ mount: SavedSMBMount) -> String {
        "PairFinder could not verify the SMB share at this path. Reconnect to \(mount.address.host) or open the volume from its parent folder."
    }

    func volumeDidUnmount(_ url: URL) {
        let volume = MountedVolumePath(url.path)
        if let mount = smbMounts[volume] {
            mount.approval?.invalidate()
            smbMounts[volume]?.approval = nil
            unmountedVolumes[volume] = "The SMB share on \(mount.saved.address.host) was unmounted."
        } else {
            unmountedVolumes[volume] = "The volume \(url.lastPathComponent) was unmounted."
        }
        if volume.contains(navigation.rawPath) { reload() }
    }
    func volumeDidMount(_ url: URL) {
        let volume = MountedVolumePath(url.path)
        guard unmountedVolumes[volume] != nil else { return }
        if let mount = smbMounts[volume] {
            retrySMBMount(mount.saved)
        } else {
            unmountedVolumes.removeValue(forKey: volume)
        }
        if volume.contains(navigation.rawPath) { reload() }
    }

    func retry() {
        if let saved = activeSMBMount?.saved, unmountedVolumes[saved.volume] != nil {
            retrySMBMount(saved)
        }
        reload()
    }

    private func retrySMBMount(_ mount: SavedSMBMount) {
        if matchesCachedSource(mount) {
            smbMounts[mount.volume]?.approval = smbApproval(for: mount)
            unmountedVolumes.removeValue(forKey: mount.volume)
        } else {
            unmountedVolumes[mount.volume] = unverifiedSMBMessage(mount)
        }
    }

    func open(rawPath: Data) { tabState.navigation.open(rawPath: rawPath); reload() }
    func restore(_ tabs: PaneTabs) {
        var restored = tabs
        for saved in tabs.rememberedSMBMounts {
            let volume = saved.volume
            let previous = smbMounts[volume]
            let existing = previous?.saved == saved ? previous?.approval : nil
            let approval = matchesCachedSource(saved) ? existing ?? smbApproval(for: saved) : nil
            if previous?.approval !== approval { previous?.approval?.invalidate() }
            smbMounts[volume] = SMBMount(saved: saved, approval: approval)
            unmountedVolumes[volume] = approval == nil ? unverifiedSMBMessage(saved) : nil
        }
        // Keep existing pane protection when opening an older workspace without mount metadata.
        for mount in smbMounts.values { restored.rememberSMBMount(mount.saved) }
        tabState = restored
        reload()
    }
    func back() { guard navigation.canGoBack else { return }; tabState.navigation.back(); reload() }
    func forward() { guard navigation.canGoForward else { return }; tabState.navigation.forward(); reload() }
    func updateTabs(_ tabs: PaneTabs) {
        let changedTab = tabs.activeTabID != tabState.activeTabID
        let changedFilter = tabs.filenameFilter != filenameFilter
        tabState = tabs
        if changedTab { reload() }
        else if changedFilter { filterChanged() }
    }
    func up() {
        var path = navigation.rawPath
        while path.count > 1 && path.last == 47 { path.removeLast() }
        guard let slash = path.lastIndex(of: 47) else { open("."); return }
        open(rawPath: Data(path.prefix(max(1, slash))))
    }
    func activate() {
        guard selection.count == 1, let item = selectedItem else { return }
        activate(item)
    }

    func activate(_ item: Item) {
        if item.directory {
            if let path = String(data: item.path, encoding: .utf8) {
                let volume = MountedVolumePath(path)
                if let mount = smbMounts[volume], unmountedVolumes[volume] != nil, let source = mountSource(path) {
                    // Opening a mounted volume row is an explicit navigation. Back and Retry keep the old share guarded.
                    unmountedVolumes.removeValue(forKey: volume)
                    if let expected = mount.saved.fingerprint, source.smbFingerprint == expected {
                        smbMounts[volume]?.approval = smbApproval(for: mount.saved)
                    } else {
                        smbMounts.removeValue(forKey: volume)
                        tabState.forgetSMBMount(at: volume)
                    }
                }
            }
            open(rawPath: item.path)
        } else {
            let request = generation
            let file = item.fileURL
            Task { @MainActor [weak self] in
                do {
                    _ = try await Task.detached { try DesktopFileOpen.check(file) }.value
                    guard self?.generation == request else { return }
                    _ = try await NSWorkspace.shared.open(file, configuration: .init())
                } catch {
                    guard self?.generation == request else { return }
                    self?.error = error.localizedDescription
                }
            }
        }
    }

    func stop() {
        cancelListingUpdates()
        activeListingWorker?.cancel()
    }

    private func resetListing() {
        cancelListingUpdates()
        error = nil
        listingError = nil
        stalledNetworkFolder = nil
        rowOrder += 1
        items = []
        filteredItems = []
        selection = []
    }

    private func cancelListingUpdates() {
        generation += 1
        singleSelectedRow = nil
        sorting?.cancel()
        invalidateFilter()
        listingWatchdog?.cancel()
        listingWatchdog = nil
        publication?.cancel()
        publication = nil
        unpublishedItems.removeAll()
    }

    func reload() {
        resetListing()
        let saved = activeSMBMount?.saved
        if let saved, saved.fingerprint != nil,
           unmountedVolumes[saved.volume] == nil, !matchesCachedSource(saved) {
            smbMounts[saved.volume]?.approval?.invalidate()
            smbMounts[saved.volume]?.approval = nil
            unmountedVolumes[saved.volume] = unverifiedSMBMessage(saved)
        }
        if let unmounted = unmountedVolumes.first(where: { $0.key.contains(navigation.rawPath) }) {
            activeListingWorker?.cancel()
            waiting = false
            loading = false
            listingError = unmounted.value
            return
        }
        let path = navigation.rawPath
        let worker = saved != nil || CachedMounts.isNetworkPath(path) ? networkListingWorker : localWorkerForListing()
        startListing(path: path, worker: worker)
    }

    private func startListing(path: Data, worker: ListingWorker, canReroutePending: Bool = true) {
        if activeListingWorker !== worker {
            activeListingWorker?.cancel()
            activeListingWorker = worker
        }
        let request = generation
        loading = true
        listingIdleDeadline = .now() + listingIdleTimeout
        watchListingProgress(request: request, canReroutePending: canReroutePending)
        let beforeLaunch = beforeListingLaunch.map { launch in { try launch(path) } }
        waiting = worker.submitListing(executable: listingExecutable, rawPath: path, beforeLaunch: beforeLaunch,
                                       onStart: { [weak self] in
            guard let self, self.generation == request else { return }
            self.waiting = false
            self.listingIdleDeadline = .now() + self.listingIdleTimeout
        }, onRows: { [weak self] rows in
            guard let self, self.generation == request else { return }
            self.listingIdleDeadline = .now() + self.listingIdleTimeout
            self.unpublishedItems.append(contentsOf: rows)
            self.publishSoon(request: request)
        }) { [weak self] result in
            self?.finishListing(result, request: request)
        }
    }

    private func localWorkerForListing() -> ListingWorker {
        guard localListingTimedOut else { return localListingWorker }
        // Cancellation may leave the helper blocked while resolving a symlink on a remote mount.
        if localListingWorker.isRunning {
            guard spareLocalListingWorker?.isRunning != true else { return localListingWorker }
            let spare = spareLocalListingWorker ?? ListingWorker()
            spareLocalListingWorker = localListingWorker
            localListingWorker = spare
        }
        localListingTimedOut = false
        return localListingWorker
    }

    private func watchListingProgress(request: Int, canReroutePending: Bool) {
        // Advance the deadline as rows arrive without scheduling work for every batch.
        let watchdog = DispatchWorkItem { [weak self] in
            guard let self, self.generation == request else { return }
            if DispatchTime.now() < self.listingIdleDeadline {
                self.watchListingProgress(request: request, canReroutePending: canReroutePending)
            } else {
                let wasPending = self.activeListingWorker?.cancelAndReportPending() ?? false
                if self.activeListingWorker === self.localListingWorker {
                    self.localListingTimedOut = true
                    if canReroutePending, wasPending,
                       !self.localListingWorker.isRunning || self.spareLocalListingWorker?.isRunning != true {
                        // The current folder never started. Give it an idle worker before reporting a timeout.
                        self.startListing(path: self.navigation.rawPath, worker: self.localWorkerForListing(),
                                          canReroutePending: false)
                        return
                    }
                }
                if let path = String(data: self.navigation.rawPath, encoding: .utf8), path.first == "/" {
                    let folder = URL(fileURLWithPath: path, isDirectory: true)
                    if CachedMounts.isNetworkFolder(folder) { self.stalledNetworkFolder = folder }
                }
                self.finishListing(.failure(ListingTimeout()), request: request)
            }
        }
        listingWatchdog = watchdog
        DispatchQueue.main.asyncAfter(deadline: listingIdleDeadline, execute: watchdog)
    }

    private func finishListing(_ result: Result<Void, Error>, request: Int) {
        guard generation == request else { return }
        waiting = false
        listingWatchdog?.cancel()
        listingWatchdog = nil
        publication?.cancel()
        publication = nil
        if case .failure(let error) = result { listingError = "Incomplete listing: \(error.localizedDescription)" }
        let items = items + unpublishedItems
        unpublishedItems.removeAll()
        sorting = Task.detached(priority: .userInitiated) { [weak self, items] in
            guard let sorted = try? items.sorted(by: { first, second in
                try Task.checkCancellation()
                return first.rawName.withUnsafeBytes { (firstName: UnsafeRawBufferPointer) in
                    second.rawName.withUnsafeBytes { (secondName: UnsafeRawBufferPointer) in
                        let prefixCount = min(firstName.count, secondName.count)
                        let shorterNameFirst = firstName.count < secondName.count
                        guard prefixCount > 0 else { return shorterNameFirst }
                        // Nonempty buffers have base addresses, and memcmp compares unsigned bytes.
                        let comparison = memcmp(firstName.baseAddress!, secondName.baseAddress!, prefixCount)
                        return comparison == 0 ? shorterNameFirst : comparison < 0
                    }
                }
            }) else { return }
            await self?.finishSorting(sorted, request: request)
        }
    }

    func updateListingViewportRows(_ rows: Int) {
        viewportBatchSize = max(Self.initialBatchSize, rows)
    }

    private func publishSoon(request: Int) {
        let published = items.count
        let available = published + unpublishedItems.count
        func reaches(_ target: Int) -> Bool { published < target && available >= target }

        // Show the first row and initial batch promptly. If they fit in a tall
        // viewport, also publish as soon as there are enough rows to scroll.
        if published == 0 || reaches(Self.initialBatchSize) || reaches(viewportBatchSize) {
            publication?.cancel()
            publication = nil
            publishRows()
        } else if publication == nil {
            let publication = DispatchWorkItem { [weak self] in
                guard let self, self.generation == request else { return }
                self.publication = nil
                self.publishRows()
            }
            self.publication = publication
            DispatchQueue.main.asyncAfter(deadline: .now() + listingPublishDelay, execute: publication)
        }
    }

    private func publishRows() {
        guard !unpublishedItems.isEmpty else { return }
        items.append(contentsOf: unpublishedItems)
        unpublishedItems.removeAll(keepingCapacity: true)
        resumeFilter()
    }

    @MainActor
    private func finishSorting(_ sorted: [Item], request: Int) {
        guard generation == request else { return }
        invalidateFilter()
        rowOrder += 1
        items = sorted
        loading = false
        sorting = nil
        resumeFilter()
    }

    private func filterChanged() {
        invalidateFilter()
        rowOrder += 1
        selection = []
        filteredItems = []
        resumeFilter()
    }

    private func invalidateFilter() {
        filterRevision += 1
        filtering?.cancel()
        filtering = nil
        filterScannedRows = 0
    }

    private func resumeFilter() {
        let query = filterQuery
        guard filtering == nil, !query.isEmpty, filterScannedRows < items.count else { return }
        let revision = filterRevision
        let remaining = items[filterScannedRows...]
        filtering = Task.detached(priority: .userInitiated) { [weak self] in
            var matches: [Item] = []
            for item in remaining {
                guard !Task.isCancelled else { return }
                if item.name.localizedStandardContains(query) { matches.append(item) }
            }
            await self?.finishFiltering(matches, through: remaining.endIndex, revision: revision)
        }
    }

    @MainActor
    private func finishFiltering(_ matches: [Item], through end: Int, revision: Int) {
        guard filterRevision == revision else { return }
        filtering = nil
        let replace = filterScannedRows == 0
        filterScannedRows = end
        if replace {
            rowOrder += 1
            filteredItems = matches
        } else {
            filteredItems.append(contentsOf: matches)
        }
        resumeFilter()
    }
}

@main
@MainActor
struct MacShellSpike: App {
    @NSApplicationDelegateAdaptor(DesktopFolderOpen.self) private var desktop
    // Keep the monitor for the app lifetime. The views that display its status observe it.
    @State private var space = SpaceModel()
    @StateObject private var scheduledReviews = ScheduledReviewsModel()
    @StateObject private var browserPreferences = BrowserPreferences()

    var body: some Scene {
        let schedule = scheduledReviews
        // DesktopFolderOpen handles the request. SwiftUI opens the initial
        // browser on macOS 15 and 26. On macOS 27, opting in opens a duplicate.
        WindowGroup("PairFinder", id: "browser", for: DesktopFolderRequest.self) { $request in
            BrowserScene(desktop: desktop, request: request, space: space)
                .environmentObject(browserPreferences)
                .frame(minWidth: 700, minHeight: 400)
        }
        .handlesExternalEvents(matching: BrowserScene.desktopFolderEvents)
        .commands {
            ScheduledReviewCommands(model: schedule)
            WikiTopicCommands()
            BrowserFileCommands()
        }
        Window("Wiki Topic", id: "wiki-topic") { WikiTopicView(schedule: schedule) }
            .handlesExternalEvents(matching: [])
        WindowGroup("Compare Folders", id: "desktop-comparison", for: DesktopFolderRequest.self) { $request in
            if let request, let right = request.right {
                DesktopComparisonScene(left: request.left, right: right).environmentObject(space)
            }
        }
        .handlesExternalEvents(matching: [])
        .commandsRemoved()
        Window("Free Space", id: "free-space") { FreeSpaceView(model: space) }
            .handlesExternalEvents(matching: [])
        Window("Tag Collections", id: "tag-collections") { TagCollectionsView() }
            .handlesExternalEvents(matching: [])
        Window("Scheduled Reviews", id: "scheduled-reviews") {
            ScheduledReviewsWindow(model: schedule).environmentObject(space)
        }
            .handlesExternalEvents(matching: [])
        Settings { BrowserSettingsView(preferences: browserPreferences) }
            .handlesExternalEvents(matching: [])
        WindowGroup("Disk Usage", for: DiskUsageRequest.self) { $request in
            if let request { DiskUsageWindow(request: request).environmentObject(space) }
        }
        .handlesExternalEvents(matching: [])
    }
}

private struct SSHBrowserPresentationKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

private struct OrganizeFolderKey: FocusedValueKey {
    typealias Value = () -> Void
}

private extension FocusedValues {
    var sshBrowserPresentation: Binding<Bool>? {
        get { self[SSHBrowserPresentationKey.self] }
        set { self[SSHBrowserPresentationKey.self] = newValue }
    }

    var organizeFolder: (() -> Void)? {
        get { self[OrganizeFolderKey.self] }
        set { self[OrganizeFolderKey.self] = newValue }
    }
}

private struct BrowserFileCommands: Commands {
    @FocusedValue(\.organizeFolder) private var organizeFolder
    @FocusedBinding(\.sshBrowserPresentation) private var isPresented

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("Organize a Folder…") { organizeFolder?() }
                .disabled(organizeFolder == nil)
            Button("Browse SSH…") { isPresented = true }
                .disabled(isPresented != false)
        }
    }
}

extension SpringCleaningRequest {
    init(selectedFolder: URL) throws {
        try self.init(root: DesktopFolderRequest.folderPath(selectedFolder, localVolumeOnly: true))
    }
}

private struct BrowserScene: View {
    static let desktopFolderEvents: Set<String> =
        [15, 26].contains(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
            ? ["file://", "pairfinder://"] : []

    @Environment(\.openWindow) private var openWindow
    @State private var launchFolder: Data?
    let desktop: DesktopFolderOpen
    let request: DesktopFolderRequest?
    let space: SpaceModel

    @ViewBuilder
    var body: some View {
        let view = ShellView(request: request, launchFolder: launchFolder, space: space,
                             connectDesktop: connectDesktop)
        if Self.desktopFolderEvents.isEmpty {
            view
        } else {
            view.handlesExternalEvents(preferring: [], allowing: Self.desktopFolderEvents)
        }
    }

    private func connectDesktop() -> Data? {
        let open = openWindow
        var connecting = true
        let pendingLaunchFolder = desktop.connect { opened, opensInInitialBrowser in
            if opensInInitialBrowser, request == nil {
                // A pending folder is returned directly to the initial browser.
                // Only a later delivery needs to update the view's state.
                if !connecting { launchFolder = opened.left }
            } else {
                open(id: opened.right == nil ? "browser" : "desktop-comparison", value: opened)
            }
        }
        connecting = false
        return request == nil ? pendingLaunchFolder : nil
    }
}

private struct DesktopComparisonScene: View {
    @EnvironmentObject private var space: SpaceModel
    @StateObject private var overlay = ImageOverlayModel()
    let left: Data
    let right: Data

    var body: some View {
        ComparisonSheet(leftPath: left, rightPath: right, selectedPair: nil, recoveryFolder: nil,
                        refresh: { space.sample() }, imageOverlay: overlay, runOnAppear: true)
    }
}

private struct BrowserSpaceWarning: View {
    @ObservedObject var space: SpaceModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let warning = space.warningMessage {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Label(warning, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .lineLimit(2)
                    Spacer()
                    Button("Review Free Space") {
                        space.selectWarningVolume()
                        openWindow(id: "free-space")
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                Divider()
            }
            .background(.bar)
        }
    }
}

private struct BrowserWindowToolbar: View {
    @ObservedObject var space: SpaceModel
    @Environment(\.openWindow) private var openWindow
    let items: [BrowserToolbar.Item]
    let onWindow: (NSWindow?) -> Void

    var body: some View {
        let freeSpace = BrowserToolbar.Item(title: "Free Space",
                                           symbol: space.warning ? "exclamationmark.circle" : "internaldrive",
                                           help: space.message, action: { openWindow(id: "free-space") })
        BrowserToolbar(items: [freeSpace] + items, onWindow: onWindow)
    }
}

@MainActor
func startBrowserTabSession(left: PaneModel, right: PaneModel,
                            saved: (left: Data?, right: Data?, activePane: PreviewPaneFocus.Pane),
                            launchFolder: Data?, activate: (PreviewPaneFocus.Pane) -> Void) -> Bool {
    let decoder = JSONDecoder()
    var leftTabs = saved.left.flatMap { try? decoder.decode(PaneTabs.self, from: $0) } ?? left.tabState
    let rightTabs = saved.right.flatMap { try? decoder.decode(PaneTabs.self, from: $0) } ?? right.tabState
    var navigatedToLaunchFolder = false
    if let launchFolder, launchFolder != leftTabs.navigation.rawPath {
        leftTabs.navigation.open(rawPath: launchFolder)
        navigatedToLaunchFolder = true
    }
    activate(launchFolder == nil ? saved.activePane : .left)
    left.restore(leftTabs)
    right.restore(rightTabs)
    return navigatedToLaunchFolder
}

private struct ShellView: View {
    let launchFolder: Data?
    private let space: SpaceModel
    private let connectDesktop: () -> Data?
    private let restoresBrowserLayout: Bool
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject private var browserPreferences: BrowserPreferences
    private typealias Pane = PreviewPaneFocus.Pane
    private struct SkillInspection: Identifiable {
        let review: SkillReview
        let replacing: ReviewedSkills.Entry?

        var id: UUID { review.id }
    }
    @StateObject private var left: PaneModel
    @StateObject private var right: PaneModel
    @SceneStorage("PairFinder.leftTabs") private var storedLeftTabs: Data?
    @SceneStorage("PairFinder.rightTabs") private var storedRightTabs: Data?
    @SceneStorage("PairFinder.activePane") private var storedActivePane: Pane = .left
    @State private var restoredTabs = false
    @State private var focus: Pane?
    @FocusState private var pathFocus: Pane?
    @FocusState private var filterFocus: Pane?
    @State private var keyMonitor: Any?
    @State private var window: NSWindow?
    @State private var previewOpen = false
    @State private var lastActive = PreviewPaneFocus()
    @State private var previewWorker = PreviewWorker()
    @State private var purposeFolder: String?
    @State private var questionRequest: FolderQuestionRequest?
    @State private var harnessRequest: ExternalHarnessRequest?
    @State private var cleaningRequest: SpringCleaningRequest?
    @State private var skillInspection: SkillInspection?
    @AppStorage("PairFinder.reviewedSkills") private var storedReviewedSkills = Data()
    @State private var cleaningWorker = ListingWorker()
    @State private var cleaningHistoryOpen = false
    @State private var comparisonRequest: ComparisonRequest?
    @State private var sshBrowserOpen = false
    @State private var cloudBrowserOpen = false
    @State private var sshSendRequest: SSHSendRequest?
    @State private var providerRelayRequest: ProviderRelayRequest?
    @State private var sendToDestinationsOpen = false
    @AppStorage("PairFinder.sendToDestinations") private var storedSendToDestinations = Data()
    @State private var smbConnectRequest: SMBConnectRequest?
    @State private var duplicateRequest: ExactDuplicatesRequest?
    @State private var revisionsRequest: DocumentRevisionsRequest?
    @State private var archiveRequest: ColdStorageRequest?
    @State private var textDiffRequest: TextDiffRequest?
    @State private var textDiffWorker = ListingWorker()
    @StateObject private var imageOverlay = ImageOverlayModel()
    @State private var photoVariantReview: PhotoVariantReviewRequest?
    @State private var videoVariantReview: VideoVariantReviewRequest?
    @State private var openWithItem: Item?
    @State private var zipItem: Item?
    @State private var videoItem: Item?
    @State private var teachingSelection: SelectionStatusInput?
    @State private var conversionRequest: ProtectedConversionRequest?
    @State private var finderTagSelection: FinderTagSelection?
    @State private var finderTagUndo: FinderTagUndo?
    @State private var recoveryRequest: RecoveryRequest?
    @State private var recoveryFolder: Data?
    @State private var fileAction: FileAction?
    @State private var copyReviewWorker = ListingWorker()
    @State private var fileNameBatch: FileNameBatch?
    @State private var fileTransfer: FileTransfer?
    @State private var incomingTransfer: UUID?
    @State private var workspacesOpen = false
    @State private var workspaceToOpen: NamedWorkspace?
    @State private var paneFocusRequest = 0

    init(request: DesktopFolderRequest?, launchFolder: Data?, space: SpaceModel,
         connectDesktop: @escaping () -> Data?) {
        self.launchFolder = launchFolder
        self.space = space
        self.connectDesktop = connectDesktop
        restoresBrowserLayout = request == nil
        let home = Data(NSHomeDirectory().utf8)
        _left = StateObject(wrappedValue: PaneModel(path: request?.left ?? home, startsListing: false))
        _right = StateObject(wrappedValue: PaneModel(path: request?.right ?? home, startsListing: false))
    }

    private var activeModel: PaneModel { lastActive.active == .right ? right : left }
    private func statusSelection(limit: Int?) -> SelectionStatusInput {
        let model = activeModel
        let selected = model.selection
        guard !selected.isEmpty else { return SelectionStatusInput(items: [], count: 0) }
        if selected.count == 1, limit != 0 {
            return SelectionStatusInput(items: model.selectedItems, count: selected.count)
        }
        let items = model.items.lazy.filter { selected.contains($0.id) }.prefix(limit ?? selected.count)
        return SelectionStatusInput(items: Array(items), count: selected.count)
    }
    private var sendToDestinations: [SendToDestination] {
        (try? JSONDecoder().decode([SendToDestination].self, from: storedSendToDestinations)) ?? []
    }
    private var reviewedSkills: ReviewedSkills {
        (try? JSONDecoder().decode(ReviewedSkills.self, from: storedReviewedSkills)) ?? ReviewedSkills()
    }

    private var selectedFiles: (left: Item, right: Item)? {
        guard let leftFile = left.selectedFile, let rightFile = right.selectedFile else { return nil }
        return (leftFile, rightFile)
    }

    var body: some View {
        HSplitView {
            HSplitView {
                pane("Left", model: left, pane: .left)
                    .background {
                        if restoresBrowserLayout { BrowserLayoutAnchor() }
                    }
                pane("Right", model: right, pane: .right)
            }
            if previewOpen {
                PreviewPane(selection: activeModel.selectedItem, worker: previewWorker, close: closePreview)
                    .frame(minWidth: 220, idealWidth: 320, maxWidth: 500)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            BrowserSpaceWarning(space: space)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            let fields = SelectionFieldKind.allCases.compactMap { kind -> (SelectionFieldKind, String)? in
                guard let field = browserPreferences.selectionField(kind), field.isEnabled else { return nil }
                return (kind, field.label)
            }
            let labels = Dictionary(uniqueKeysWithValues: fields)
            if !labels.isEmpty {
                let needsFullSelection = labels[.fileSize] != nil || labels[.fileCount] != nil
                let selection = statusSelection(limit: needsFullSelection ? nil : SelectionVideoDuration.limit)
                VStack(spacing: 4) {
                    Divider()
                    SelectionStatusReadouts(labels: labels, selection: selection)
                    .font(.caption)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 5)
                }
                .background(.bar)
            }
        }
        .background(BrowserWindowToolbar(space: space, items: toolbarItems, onWindow: { window = $0 }))
        .sheet(item: $skillInspection) { inspection in
            SkillReviewSheet(review: inspection.review, replacing: inspection.replacing) { sample in
                var library = reviewedSkills
                try library.enable(inspection.review, replacing: inspection.replacing, sample: sample)
                storedReviewedSkills = try JSONEncoder().encode(library)
            }
        }
        .sheet(item: $harnessRequest) { request in
            ExternalHarnessSheet(request: request) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $cleaningRequest) { request in
            SpringCleaningSheet(request: request, worker: cleaningWorker, recoveryFolder: $recoveryFolder, onChange: {
                left.reload()
                right.reload()
                space.sample()
            })
        }
        .sheet(isPresented: $cleaningHistoryOpen) {
            CleaningHistorySheet {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $questionRequest) { request in
            let model = request.pane == .left ? left : right
            FolderQuestionSheet(request: request, isFolderCurrent: { model.navigation.rawPath == request.root },
                                onFileChange: {
                left.reload()
                right.reload()
                space.sample()
            }) { parent in
                guard model.generation == request.generation else { return false }
                if !parent.isEmpty {
                    var path = request.root
                    if path.last != 47 { path.append(47) }
                    path.append(parent)
                    model.open(rawPath: path)
                }
                focus = request.pane
                return true
            }
        }
        .sheet(item: $textDiffRequest) { request in
            TextDiffSheet(request: request, worker: textDiffWorker) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $photoVariantReview) { request in
            PhotoVariantReviewSheet(request: request)
        }
        .sheet(item: $videoVariantReview) { request in
            VideoVariantReviewSheet(request: request)
        }
        .sheet(item: $duplicateRequest) { request in
            ExactDuplicatesSheet(request: request)
        }
        .sheet(item: $revisionsRequest) { request in
            DocumentRevisionsSheet(request: request)
        }
        .sheet(item: $archiveRequest) { request in
            ColdStorageSheet(request: request, recoveryFolder: $recoveryFolder) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $comparisonRequest) { request in
            ComparisonSheet(
                leftPath: request.leftPath,
                rightPath: request.rightPath,
                selectedPair: request.selectedPair,
                recoveryFolder: recoveryFolder,
                refresh: {
                    left.reload()
                    right.reload()
                    space.sample()
                },
                imageOverlay: imageOverlay
            )
        }
        .focusedSceneValue(\.organizeFolder, chooseFolderToOrganize)
        .focusedSceneValue(\.sshBrowserPresentation, $sshBrowserOpen)
        .sheet(isPresented: $sshBrowserOpen) {
            SSHBrowserSheet(localFolder: activeModel.navigation.rawPath, recoveryFolder: recoveryFolder) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(isPresented: $cloudBrowserOpen) {
            CloudBrowserSheet(localFolder: activeModel.navigation.rawPath, recoveryFolder: recoveryFolder) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $sshSendRequest) { request in
            SSHBrowserSheet(localFolder: request.localFolder, recoveryFolder: recoveryFolder, sendRequest: request) {}
        }
        .sheet(item: $providerRelayRequest) { request in
            ProviderRelaySheet(request: request)
        }
        .sheet(isPresented: $sendToDestinationsOpen) {
            SendToDestinationsSheet(destinations: Binding(get: { sendToDestinations }, set: {
                if let encoded = try? JSONEncoder().encode($0) { storedSendToDestinations = encoded }
            }))
        }
        .sheet(item: $smbConnectRequest) { request in
            SMBConnectSheet(target: request.pane == .left ? "left" : "right", reconnecting: request.reconnecting) { path, address in
                let model = request.pane == .left ? left : right
                return request.open(path, address: address, in: model, currentRequestID: smbConnectRequest?.id)
            }
        }
        .sheet(isPresented: $workspacesOpen, onDismiss: restoreSelectedWorkspace) {
            WorkspaceSheet(left: left.tabState, right: right.tabState, focus: lastActive.active) {
                workspaceToOpen = $0
            }
        }
        .sheet(item: $finderTagSelection) { selection in
            FinderTagSheet(selection: selection, undo: $finderTagUndo)
        }
        .sheet(item: $openWithItem) { item in
            OpenWithSheet(file: item.fileURL, name: item.name)
        }
        .sheet(item: $zipItem) { item in
            ZIPBrowserSheet(path: item.path, name: item.name) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $videoItem) { item in
            VideoInspectionSheet(file: item.fileURL)
        }
        .sheet(item: $teachingSelection) { selection in
            TeachInterfaceSheet(preferences: browserPreferences, selection: selection)
        }
        .sheet(item: $conversionRequest) { request in
            ProtectedConversionSheet(source: request.source, recipe: request.recipe, recoveryFolder: recoveryFolder) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $recoveryRequest) { request in
            RecoverySheet(selectedItems: request.selectedItems, startingDirectory: request.startingDirectory, root: $recoveryFolder) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $fileAction) { action in
            FileActionSheet(action: action, recoveryRoot: recoveryFolder) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $fileNameBatch) { request in
            FileNameBatchSheet(request: request) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: $fileTransfer) { request in
            FileTransferSheet(request: request) {
                left.reload()
                right.reload()
                space.sample()
            }
        }
        .sheet(item: Binding(get: { purposeFolder.map(PurposeFolder.init) }, set: { purposeFolder = $0?.path })) { folder in
            PurposeSheet(folder: folder.path)
        }
        .onChange(of: [left.navigation.rawPath, right.navigation.rawPath]) { _ in
            guard let request = questionRequest else { return }
            let model = request.pane == .left ? left : right
            if model.navigation.rawPath != request.root { questionRequest = nil }
        }
        .onChange(of: focus) { lastActive.record($0) }
        .onChange(of: pathFocus) { lastActive.record($0) }
        .onChange(of: filterFocus) { pane in
            guard let pane else { return }
            lastActive.record(pane)
            focus = pane
        }
        .onChange(of: lastActive.active) { storedActivePane = $0 }
        .onChange(of: launchFolder) { folder in
            if restoredTabs { openLaunchFolder(folder) }
        }
        .onReceive(left.$tabState) { tabs in
            if restoredTabs { saveTabs(tabs, to: $storedLeftTabs) }
        }
        .onReceive(right.$tabState) { tabs in
            if restoredTabs { saveTabs(tabs, to: $storedRightTabs) }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .receive(on: DispatchQueue.main)) { notification in
            guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            left.volumeDidUnmount(url)
            right.volumeDidUnmount(url)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: DispatchQueue.main)) { notification in
            guard let url = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            left.volumeDidMount(url)
            right.volumeDidMount(url)
        }
        .onAppear {
            // Use scene storage and any folder the delegate has already validated before listing.
            restoreTabSession(launchFolder: connectDesktop() ?? launchFolder)
            focus = lastActive.active
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard let window, NSApp.keyWindow === window, event.window === window else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .shift, .option, .control])
                let character = event.charactersIgnoringModifiers?.lowercased()
                if modifiers == .command, character == "l" {
                    filterFocus = nil
                    pathFocus = lastActive.active
                    return nil
                }
                guard Self.isPaneResponder(window.firstResponder), let active = focus else { return event }
                let model = active == .left ? left : right
                if event.keyCode == 49 && modifiers.isEmpty {
                    previewOpen.toggle()
                    return nil
                }
                if event.keyCode == 48 && modifiers.subtracting(.shift).isEmpty {
                    focus = active == .left ? .right : .left
                    return nil
                }
                if event.keyCode == 36 && modifiers.isEmpty { model.activate(); return nil }
                if modifiers == .command {
                    if let navigation = browserPreferences.keyboard.navigationAlias(for: character) {
                        switch navigation {
                        case .back: model.back()
                        case .forward: model.forward()
                        }
                        return nil
                    }
                    switch character {
                    case "c": copy(model.selectedItems, from: model); return nil
                    case "v": paste(into: model); return nil
                    default: break
                    }
                    switch event.keyCode {
                    case 123: model.back(); return nil
                    case 124: model.forward(); return nil
                    case 126: model.up(); return nil
                    case 15: model.retry(); return nil
                    case 31: model.activate(); return nil
                    default: break
                    }
                }
                return event
            }
        }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            incomingTransfer = nil
            left.stop()
            right.stop()
            previewWorker.cancel()
            copyReviewWorker.cancel()
            textDiffWorker.cancel()
            cleaningWorker.cancel()
        }
    }

    private func restoreTabSession(launchFolder: Data?) {
        guard !restoredTabs else { return }
        let saved = (left: storedLeftTabs, right: storedRightTabs, activePane: storedActivePane)
        let navigatedToLaunchFolder = startBrowserTabSession(left: left, right: right, saved: saved,
                                                             launchFolder: launchFolder, activate: focusPane)
        restoredTabs = true
        if launchFolder != nil { storedActivePane = .left }
        if navigatedToLaunchFolder {
            saveTabs(left.tabState, to: $storedLeftTabs)
        }
    }

    private func saveTabs(_ tabs: PaneTabs, to storage: Binding<Data?>) {
        if let data = try? JSONEncoder().encode(tabs.anchoringRelativePaths()), data != storage.wrappedValue {
            storage.wrappedValue = data
        }
    }

    private func openLaunchFolder(_ folder: Data?) {
        guard let folder else { return }
        focusPane(.left)
        if folder != left.navigation.rawPath { left.open(rawPath: folder) }
    }

    private func copy(_ items: [Item], from model: PaneModel) {
        guard !items.isEmpty else { return }
        if !FinderTransfer.write(items.map(\.fileURL), to: .general) {
            model.error = "Unable to copy the selected files to the clipboard."
        }
    }

    private var toolbarItems: [BrowserToolbar.Item] {
        [
            .init(title: "Disk Usage", symbol: "chart.pie", help: "Scan disk usage in the active pane’s folder",
                  action: { openWindow(value: DiskUsageRequest(root: activeModel.navigation.rawPath)) }),
            .init(title: "Workspaces", action: { workspacesOpen = true }),
            .init(title: "Tag Collections…", action: { openWindow(id: "tag-collections") }),
            .init(title: "Spring Cleaning", help: "Review a folder using local filenames and metadata",
                  menuVersion: storedReviewedSkills, menu: springCleaningMenu),
            .init(title: "Ask PairFinder…", action: {
                let model = activeModel
                let item = model.selection.count == 1 ? model.selectedItem : nil
                let leaf = item.flatMap { $0.directory ? nil : $0.rawName }
                questionRequest = FolderQuestionRequest(root: model.navigation.rawPath, selection: leaf,
                                                        pane: lastActive.active, generation: model.generation)
            }),
            .init(title: "Teach Interface…", help: "Preview, enable, or manage a selection status field", action: {
                teachingSelection = statusSelection(limit: SelectionStatusInput.previewLimit)
            }),
            .init(title: "Compare", action: { comparisonRequest = ComparisonRequest(left: left, right: right) }),
            .init(title: "Google Drive…", action: { cloudBrowserOpen = true }),
            .init(title: "SSH…", action: { sshBrowserOpen = true }),
            .init(title: "SMB…", action: {
                smbConnectRequest = SMBConnectRequest(pane: lastActive.active, model: activeModel, reconnecting: nil)
            }),
            .init(title: "Exact Duplicates…", help: "Find byte-identical files in the active folder and its subfolders",
                  action: { duplicateRequest = ExactDuplicatesRequest(root: activeModel.navigation.rawPath) }),
            .init(title: "Document Revisions…", help: "Review probable revisions in the active local folder",
                  action: { revisionsRequest = DocumentRevisionsRequest(root: activeModel.navigation.rawPath) }),
            .init(title: "Recovery", action: {
                let model = activeModel
                let path = model.navigation.rawPath
                recoveryRequest = RecoveryRequest(selectedItems: model.selectedItems.map(\.path)) {
                    model.listedDirectoryURL(for: path)
                }
            }),
            .init(title: "New", menu: newFileMenu),
            .init(title: "Paste Files", action: { paste(into: activeModel) }),
            .init(title: "Cold Storage…", action: {
                let model = activeModel
                archiveRequest = ColdStorageRequest(source: model.navigation.rawPath,
                                                    names: model.selectedItems.map(\.rawName))
            }),
            .init(title: "Text Diff…", help: "Select a file in each pane to compare their text",
                  isEnabled: selectedFiles != nil, action: {
                guard let files = selectedFiles else { return }
                textDiffRequest = TextDiffRequest.selectedPair(left: files.left, right: files.right)
            })
        ]
    }

    private func newFileMenu() -> [BrowserToolbar.MenuEntry] {
        [
            .button("New File…") { reviewNewItem(.create, name: "Untitled") },
            .button("New Folder…") { reviewNewItem(.createFolder, name: "Untitled Folder") },
            .separator,
            .button("New Files…") { reviewNewItem(.create) },
            .button("New Folders…") { reviewNewItem(.createFolder) }
        ]
    }

    private func reviewNewItem(_ kind: FileAction.Kind, name: String? = nil) {
        guard let target = fileOperationTarget(activeModel) else { return }
        if let name {
            fileAction = FileAction(kind: kind, source: nil, destinationFolder: target.path,
                                    initialName: Data(name.utf8), smbApprovals: target.approvals)
        } else {
            fileNameBatch = FileNameBatch(kind: kind, destination: target.path, smbApprovals: target.approvals)
        }
    }

    private func springCleaningMenu() -> [BrowserToolbar.MenuEntry] {
        var menu: [BrowserToolbar.MenuEntry] = [
            .button("Organize a Folder…", action: chooseFolderToOrganize),
            .button("Review Folder…") {
                cleaningRequest = SpringCleaningRequest(root: activeModel.navigation.rawPath)
            },
            .button("Open Skill…") { openCleaningSkill() },
            .button("Add Skill to Menu…") { openCleaningSkill(addToMenu: true) }
        ]
        let entries = reviewedSkills.entries
        if !entries.isEmpty { menu.append(.submenu("Reviewed Skills", reviewedSkillEntries(entries))) }
        menu.append(.button("History…") { cleaningHistoryOpen = true })
        return menu
    }

    private func reviewedSkillEntries(_ entries: [ReviewedSkills.Entry]) -> [BrowserToolbar.MenuEntry] {
        var menu = entries.filter(\.enabled).compactMap { entry -> BrowserToolbar.MenuEntry? in
            guard let skill = entry.current.skill else { return nil }
            return .button("Run \(skill.name)…") {
                cleaningRequest = SpringCleaningRequest(root: activeModel.navigation.rawPath, skill: skill)
            }
        }
        if entries.contains(where: \.enabled) { menu.append(.separator) }
        for entry in entries {
            guard let skill = entry.current.skill else { continue }
            var manage: [BrowserToolbar.MenuEntry] = []
            if let revision = entry.current.revision { manage.append(.label("Current revision: \(revision)")) }
            manage += [
                .button("Reload Skill…") { reloadSkill(entry) },
                .button("Restore Previous Revision", enabled: entry.previous != nil) {
                    changeReviewedSkills { $0.restore(at: entry.id) }
                },
                .button(entry.enabled ? "Disable Menu Item" : "Enable Saved Menu Item") {
                    changeReviewedSkills { $0.setEnabled(!entry.enabled, at: entry.id) }
                },
                .button("Remove from Library") {
                    changeReviewedSkills { $0.remove(at: entry.id) }
                }
            ]
            menu.append(.submenu("Manage \(skill.name)", manage))
        }
        return menu
    }

    private func changeReviewedSkills(_ change: (inout ReviewedSkills) -> Void) {
        var library = reviewedSkills
        change(&library)
        do { storedReviewedSkills = try JSONEncoder().encode(library) }
        catch { showSkillError(error) }
    }

    private func reloadSkill(_ entry: ReviewedSkills.Entry) {
        do {
            let review = try SkillImport.inspect(from: entry.id)
            skillInspection = SkillInspection(review: review, replacing: entry)
        } catch { showSkillError(error) }
    }

    private func chooseFolderToOrganize() {
        guard let window, window.attachedSheet == nil, cleaningRequest == nil else { return }
        FolderPanel.choose(in: window, message: "Choose an existing folder to review with Spring Cleaning.",
                           directory: nil, canCreate: false) { folder in
            guard let folder else { return }
            Task { @MainActor in
                guard window.isVisible else { return }
                do { cleaningRequest = try SpringCleaningRequest(selectedFolder: folder) }
                catch { NSAlert(error: error).beginSheetModal(for: window) }
            }
        }
    }

    private func openCleaningSkill(addToMenu: Bool = false) {
        let root = activeModel.navigation.rawPath
        let panel = NSOpenPanel()
        panel.title = addToMenu ? "Add Skill to Menu" : "Open Skill"
        panel.message = addToMenu
            ? "Choose a local SKILL.md to inspect and try before enabling its menu item."
            : "Choose a local SKILL.md to inspect or replay."
        panel.prompt = "Open"
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.resolvesAliases = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                if addToMenu {
                    let review = try SkillImport.inspect(from: url)
                    skillInspection = SkillInspection(review: review, replacing: reviewedSkills[review.source])
                } else {
                    switch try SkillImport.open(from: url) {
                    case .replay(let skill):
                        cleaningRequest = SpringCleaningRequest(root: root, skill: skill)
                    case .review(let review):
                        skillInspection = SkillInspection(review: review, replacing: reviewedSkills[review.source])
                    }
                }
            } catch { showSkillError(error) }
        }
    }

    private func showSkillError(_ error: Error) {
        let alert = NSAlert(error: error)
        if let window { alert.beginSheetModal(for: window) }
        else { alert.runModal() }
    }

    private func paste(into model: PaneModel) {
        receive(into: model, mode: .copy) { completion in
            completion(FinderTransfer.read(from: .general))
        }
    }

    @discardableResult
    private func receive(
        into model: PaneModel, mode: FinderTransfer.DropMode,
        read: (@escaping ([URL]) -> Void) -> Void
    ) -> Bool {
        guard window?.attachedSheet == nil, fileTransfer == nil, incomingTransfer == nil else { return false }
        // A single folder drop can navigate away even when this mount is unavailable.
        let endpoint = try? model.fileOperationEndpoint()
        if endpoint == nil && mode != .openSingleFolder {
            model.error = SMBFileOperationApproval.MountChanged().localizedDescription
            return false
        }
        let token = UUID()
        incomingTransfer = token
        let destination = model.navigation.rawPath
        let destinationTab = model.tabState.activeTabID
        read { urls in
            DispatchQueue.global(qos: .userInitiated).async {
                let input = Result {
                    try FinderTransfer.prepare(urls, openFolder: mode == .openSingleFolder, forMove: mode == .move)
                }
                DispatchQueue.main.async {
                    guard incomingTransfer == token else { return }
                    incomingTransfer = nil
                    guard model.tabState.activeTabID == destinationTab, model.navigation.rawPath == destination,
                          window?.attachedSheet == nil, fileTransfer == nil else { return }
                    switch input {
                    case .success(.folder(let path)):
                        let target: Pane = model === left ? .left : .right
                        lastActive.record(target)
                        focus = target
                        model.open(rawPath: path)
                    case .success(.files(let files)):
                        guard let endpoint else {
                            model.error = SMBFileOperationApproval.MountChanged().localizedDescription
                            return
                        }
                        let kind: FileTransfer.Kind = mode == .move ? .move : .copy
                        fileTransfer = FileTransfer(files: files, destination: endpoint.path, kind: kind,
                                                    smbApprovals: [endpoint.approval].compactMap { $0 })
                    case .failure(let error):
                        model.error = error.localizedDescription
                    }
                }
            }
        }
        return true
    }

    private func restoreSelectedWorkspace() {
        guard let workspace = workspaceToOpen else { return }
        workspaceToOpen = nil
        incomingTransfer = nil
        left.restore(workspace.leftTabs)
        right.restore(workspace.rightTabs)
        lastActive.record(workspace.focus)
        pathFocus = nil
        filterFocus = nil
        focus = workspace.focus
        paneFocusRequest += 1
    }

    private static func isPaneResponder(_ responder: NSResponder?) -> Bool {
        var current = responder
        while let value = current {
            if value is NSTextView { return false }
            if value is NSTableView { return true }
            current = value.nextResponder
        }
        return false
    }

    private func focusPane(_ pane: Pane) {
        lastActive.record(pane)
        pathFocus = nil
        filterFocus = nil
        focus = pane
    }

    private func closePreview() {
        previewOpen = false
        focusPane(lastActive.active)
        paneFocusRequest += 1
    }

    private func pane(_ title: String, model: PaneModel, pane: Pane) -> some View {
        let isFocused = (filterFocus ?? pathFocus ?? focus) == pane
        let visibleItems = model.visibleItems
        let listingGeneration = model.generation
        let filenameFilter = model.filenameFilter
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("\(title)\(isFocused ? " — Active" : "")").font(.headline)
                Button("Back") { model.back() }.disabled(!model.navigation.canGoBack)
                Button("Forward") { model.forward() }.disabled(!model.navigation.canGoForward)
                Button("Up") { model.up() }
                Button("Volumes") { model.open("/Volumes") }
                Button {
                    openTerminal(in: model)
                } label: {
                    Image(systemName: "terminal")
                }
                .accessibilityLabel("Open Local Terminal in \(title) Pane")
                .help("Open Terminal on this Mac at this pane’s folder")
                Button("Refresh", action: model.retry)
                Button("Folder Memory") { purposeFolder = String(data: model.navigation.rawPath, encoding: .utf8) }
                    .disabled(String(data: model.navigation.rawPath, encoding: .utf8) == nil)
            }.padding(.horizontal, 8)
            PaneTabBar(tabs: Binding(get: { model.tabState }, set: model.updateTabs)) {
                focusPane(pane)
            }
            .padding(.horizontal, 8)
            PathField(paneTitle: title, path: model.navigation.path,
                      editablePath: String(data: model.navigation.rawPath, encoding: .utf8),
                      focus: $pathFocus, pane: pane,
                      onOpen: model.open,
                      onDone: { pathFocus = nil; focus = pane })
                .id(model.tabState.activeTabID)
                .padding(.horizontal, 8)
            TextField("Filter by name", text: Binding(get: { model.filenameFilter }, set: { model.filenameFilter = $0 }))
                .accessibilityLabel("Filter \(title) pane by name")
                .focused($filterFocus, equals: pane)
                .padding(.horizontal, 8)
            if let share = model.smbShare {
                HStack {
                    Label(share.host, systemImage: "network").font(.caption)
                    Button("Reconnect…") {
                        smbConnectRequest = SMBConnectRequest(pane: pane, model: model, reconnecting: share)
                    }
                }.padding(.horizontal, 8)
            }
            if model.loading { ProgressView(model.waiting ? "Waiting for previous listing to stop or finish…" : "Listing incomplete — loading…").padding(8) }
            if model.filteringItems { Text("Filtering…").foregroundStyle(.secondary).padding(.horizontal, 8) }
            if let error = model.error { Text(error).foregroundColor(.red).textSelection(.enabled).padding(8) }
            if let error = model.listingError {
                VStack(alignment: .leading, spacing: 4) {
                    Text(error).foregroundColor(.red).textSelection(.enabled)
                    HStack {
                        Button("Retry") { model.retry() }
                            .accessibilityLabel("Retry listing \(title) pane")
                        if let folder = model.stalledNetworkFolder {
                            Button("Choose Network Folder…") {
                                chooseNetworkFolder(folder, in: model)
                            }
                            .disabled(model.loading)
                        }
                        if model.items.isEmpty && model.navigation.rawPath != Data(NSHomeDirectory().utf8) {
                            Button("Open Home") { model.open(NSHomeDirectory()) }
                        }
                    }
                }.padding(8)
            } else if !model.loading && !model.filteringItems && visibleItems.isEmpty && !model.items.isEmpty {
                Text("No matching items.").foregroundStyle(.secondary).padding(.horizontal, 8)
            }
            PaneTable(
                label: "\(title) pane", rows: visibleItems, order: model.rowOrder, selection: model.selection,
                rowHeight: browserPreferences.experience.rowHeight,
                wantsFocus: focus == pane && pathFocus == nil && filterFocus == nil,
                focusRequest: paneFocusRequest,
                showsThumbnails: model.smbShare == nil,
                onScrollableRowCountChange: model.updateListingViewportRows,
                onFocus: { focusPane(pane) },
                onSelect: { model.select($0, generation: listingGeneration, filenameFilter: filenameFilter) },
                onOpen: { item in
                    guard model.select([item], generation: listingGeneration, filenameFilter: filenameFilter) else { return }
                    model.activate(item)
                },
                onDrop: { urls, mode in
                    receive(into: model, mode: mode) { $0(urls) }
                },
                buildMenu: { selected, menu, share in
                    itemMenu(selected, in: model, pane: pane, menu: menu, share: share)
                }
            )
        }
        .padding(.vertical, 8)
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(isFocused ? Color.accentColor : Color.clear, lineWidth: 3))
        .frame(minWidth: 250, maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chooseNetworkFolder(_ folder: URL, in model: PaneModel) {
        guard let window, window.attachedSheet == nil, let path = MountedVolumePath.comparablePath(folder.path),
              CachedMounts.isNetworkFolder(folder) else { return }
        let generation = model.generation
        let selection = NetworkFolderSelection(path: path)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.resolvesAliases = false
        panel.directoryURL = folder
        panel.prompt = "Choose Folder"
        panel.message = "Choose this network folder to give PairFinder access and retry listing it."
        panel.delegate = selection
        panel.beginSheetModal(for: window) { [weak model] response in
            guard response == .OK, let model, model.generation == generation,
                  let url = panel.url, selection.matches(url),
                  CachedMounts.isNetworkFolder(folder) else { return }
            model.reload()
        }
    }

    private func itemMenu(_ selected: [Item], in model: PaneModel, pane: Pane,
                          menu: NSMenu, share: @escaping ([URL]) -> Void) {
        guard let item = selected.first else { return }
        let receivingPane = pane == .left ? right : left
        let destination = receivingPane.navigation.rawPath
        if selected.count == 1 {
            menu.addAction("Open", enabled: item.supportsFileHandoff) { model.activate(item) }
            if item.isZIP { menu.addAction("Browse ZIP Contents…") { zipItem = item } }
            if !item.directory {
                menu.addAction("Open With…", enabled: item.supportsFileHandoff) { openWithItem = item }
                if String(data: item.path, encoding: .utf8) != nil {
                    if LocalVideoInspector.supports(filename: item.name) {
                        menu.addAction("Inspect Video Details…") { videoItem = item }
                    }
                    if item.fileURL.pathExtension.lowercased() == "txt" {
                        menu.addAction("Convert Text to RTF…") {
                            conversionRequest = ProtectedConversionRequest(source: item.fileURL, recipe: .textToRTF)
                        }
                    }
                    if model.smbShare == nil {
                        if item.fileURL.pathExtension.lowercased() == "txt" {
                            menu.addAction("Convert Text to HTML…") {
                                conversionRequest = ProtectedConversionRequest(source: item.fileURL, recipe: .textToHTML)
                            }
                        }
                        menu.addAction("Compress to Gzip…") {
                            conversionRequest = ProtectedConversionRequest(source: item.fileURL, recipe: .gzip)
                        }
                        if item.fileURL.pathExtension.lowercased() == "gz" {
                            menu.addAction("Extract Gzip…") {
                                conversionRequest = ProtectedConversionRequest(source: item.fileURL, recipe: .gunzip)
                            }
                        }
                        if item.fileURL.pathExtension.lowercased() == "plist" {
                            menu.addAction("Convert Property List to JSON…") {
                                conversionRequest = ProtectedConversionRequest(source: item.fileURL, recipe: .plistToJSON)
                            }
                        }
                    }
                }
            }
        }
        if selected.count > 1, !selected.contains(where: \.directory), model.smbShare == nil {
            menu.addAction("Review Photo Variants…", enabled: selected.count <= PhotoVariantReview.maximumFiles) {
                photoVariantReview = PhotoVariantReviewRequest(files: selected.map(\.fileURL))
            }
            if selected.count <= VideoVariantReview.maximumFiles,
               selected.allSatisfy({ LocalVideoInspector.supports(filename: $0.name) }) {
                menu.addAction("Review Video Variants…") {
                    videoVariantReview = VideoVariantReviewRequest(files: selected.map(\.fileURL))
                }
            }
        }
        menu.addAction("Finder Tags…") {
            finderTagSelection = FinderTagSelection(targets: selected.map {
                .init(id: $0.id, name: $0.name, file: $0.fileURL)
            })
        }
        menu.addAction("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting(selected.map(\.fileURL)) }
        if browserPreferences.showsShare, selected.allSatisfy(\.supportsFileHandoff) {
            menu.addAction("Share…") { share(selected.map(\.fileURL)) }
        }
        menu.addAction("Copy") { copy(selected, from: model) }
        let regularFiles = !selected.contains(where: \.directory)
        if regularFiles {
            menu.addAction("Delegate to Local Harness…", enabled: selected.count <= 32) {
                let generation = model.generation
                let selection = model.selection
                harnessRequest = ExternalHarnessRequest(items: selected) {
                    model.generation == generation && model.selection == selection
                }
            }
        }
        menu.addSubmenu("Send To") { submenu in
            for destination in sendToDestinations {
                let enabled: Bool
                switch destination {
                case .local: enabled = true
                case .ssh: enabled = regularFiles
                case .drive: enabled = regularFiles && selected.count == 1
                }
                submenu.addAction(destination.menuTitle, enabled: enabled) { send(selected, from: model, to: destination) }
            }
            submenu.addAction("Manage Destinations…") { sendToDestinationsOpen = true }
        }
        menu.addItem(.separator())
        if selected.count > 1 {
            menu.addAction("Rename \(selected.count) Items…") { renameItems(selected, in: model) }
            menu.addAction("Copy \(selected.count) Items to Other Pane…") {
                copyToPane(selected, from: model, to: receivingPane)
            }
            menu.addAction("Move \(selected.count) Items to Other Pane…", enabled: model.navigation.rawPath != destination) {
                reviewMove(selected, from: model, to: receivingPane, kind: .move)
            }
            return
        }
        menu.addAction("Rename…") {
            reviewMove(selected, from: model, to: model, kind: .rename)
        }
        menu.addAction("Copy to Other Pane…") {
            if item.directory {
                copyToPane(selected, from: model, to: receivingPane)
            } else {
                reviewCopy(item, from: model, to: receivingPane)
            }
        }
        menu.addAction("Move to Other Pane…") {
            reviewMove(selected, from: model, to: receivingPane, kind: .move)
        }
    }

    private func openTerminal(in model: PaneModel) {
        let path = model.navigation.rawPath
        Task {
            do { try await ContextualTerminal.open(at: path) }
            catch { NSApp.presentError(error) }
        }
    }

    private func send(_ items: [Item], from model: PaneModel, to destination: SendToDestination) {
        guard !items.isEmpty else { return }
        let files = items.map { FinderTransfer.File(path: $0.path, name: $0.rawName) }
        switch destination {
        case .local(let path, _):
            guard let source = fileOperationTarget(model) else { return }
            fileTransfer = FileTransfer(files: files, destination: path, reviewDirection: "Local filesystem → Local filesystem",
                                        smbApprovals: source.approvals)
        case .ssh(let target):
            guard !items.contains(where: \.directory), let source = fileOperationTarget(model) else { return }
            sshSendRequest = SSHSendRequest(destination: target, files: files, localFolder: source.path,
                                            sourceApproval: source.approvals.first)
        case .drive(let target):
            guard items.count == 1, let item = items.first, !item.directory,
                  let path = String(data: item.path, encoding: .utf8),
                  let source = fileOperationTarget(model) else { return }
            providerRelayRequest = ProviderRelayRequest(source: path, destination: target,
                                                        sourceApproval: source.approvals.first)
        }
    }

    private func fileOperationTarget(_ target: PaneModel, from source: PaneModel? = nil)
        -> (path: Data, approvals: [SMBFileOperationApproval])? {
        do {
            let targetEndpoint = try target.fileOperationEndpoint()
            let sourceApproval = source === target ? nil : try source?.fileOperationEndpoint().approval
            return (targetEndpoint.path, [targetEndpoint.approval, sourceApproval].compactMap { $0 })
        } catch {
            (source ?? target).error = error.localizedDescription
            return nil
        }
    }

    private func renameItems(_ items: [Item], in model: PaneModel) {
        guard let target = fileOperationTarget(model) else { return }
        let generation = model.generation
        let files = items.map { FinderTransfer.File(path: $0.path, name: $0.rawName) }
        DispatchQueue.global(qos: .userInitiated).async {
            let request = FileNameBatch(kind: .rename, destination: target.path, files: files,
                                        smbApprovals: target.approvals)
            DispatchQueue.main.async {
                guard model.generation == generation, window?.attachedSheet == nil, fileNameBatch == nil else { return }
                guard request.hasMovableSources else {
                    model.error = "Batch rename requires accessible regular files or folders."
                    return
                }
                fileNameBatch = request
            }
        }
    }

    private func copyToPane(_ items: [Item], from source: PaneModel, to target: PaneModel) {
        guard let endpoint = fileOperationTarget(target, from: source) else { return }
        let files = items.map { FinderTransfer.File(path: $0.path, name: $0.rawName) }
        fileTransfer = FileTransfer(files: files, destination: endpoint.path, smbApprovals: endpoint.approvals)
    }

    private func reviewCopy(_ item: Item, from source: PaneModel, to target: PaneModel) {
        guard let endpoint = fileOperationTarget(target, from: source) else { return }
        let sourceGeneration = source.generation
        let targetGeneration = target.generation
        FileAction.reviewCopy(source: item.path, destinationFolder: endpoint.path, initialName: item.rawName,
                              sourceHost: source.smbShare?.host, smbApprovals: endpoint.approvals, on: copyReviewWorker) { result in
            guard source.generation == sourceGeneration, target.generation == targetGeneration,
                  window?.attachedSheet == nil, fileAction == nil, fileTransfer == nil, incomingTransfer == nil else { return }
            switch result {
            case .success(let action): fileAction = action
            case .failure(let error): source.error = error.localizedDescription
            }
        }
    }

    private func reviewMove(_ items: [Item], from source: PaneModel, to target: PaneModel, kind: FileAction.Kind) {
        guard let endpoint = fileOperationTarget(target, from: source) else { return }
        let sourceGeneration = source.generation
        let targetGeneration = target.generation
        let files = items.map { FinderTransfer.File(path: $0.path, name: $0.rawName) }
        Task {
            let review = await Task.detached(priority: .userInitiated) {
                Result { try FinderTransfer.reviewMove(files) }
            }.value
            guard source.generation == sourceGeneration, target.generation == targetGeneration,
                  window?.attachedSheet == nil, fileAction == nil, fileTransfer == nil else { return }
            switch review {
            case .success(let reviewed):
                if let file = reviewed.first, reviewed.count == 1 {
                    fileAction = FileAction(kind: kind, source: file.path, destinationFolder: endpoint.path,
                                            initialName: file.name, sourceIdentity: file.moveIdentity,
                                            smbApprovals: endpoint.approvals)
                } else if !reviewed.isEmpty {
                    fileTransfer = FileTransfer(files: reviewed, destination: endpoint.path, kind: .move,
                                                smbApprovals: endpoint.approvals)
                }
            case .failure(let error):
                source.error = error.localizedDescription
            }
        }
    }
}

private struct PreviewPane: View {
    let selection: Item?
    let worker: PreviewWorker
    let close: () -> Void
    @State private var details: PreviewDetails?
    @State private var mediaMetadata: PreviewDetails.MediaMetadata?
    @State private var mediaTask: Task<Void, Never>?
    @State private var error: String?
    @State private var loading = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Preview").font(.headline)
                Spacer()
                Button("Close", action: close)
            }
            if loading {
                ProgressView("Loading preview…")
            } else if let error {
                if let name = selection?.name {
                    Text(name).font(.headline).lineLimit(2).textSelection(.enabled)
                }
                Text("Preview unavailable: \(error)").textSelection(.enabled)
            } else if let details {
                Text(details.name).font(.headline).lineLimit(2).textSelection(.enabled)
                if let size = details.size, !details.isDirectory {
                    Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                if let modified = details.modified {
                    Text("Modified \(modified.formatted(date: .abbreviated, time: .shortened))")
                }
                if let duration = mediaMetadata?.duration {
                    let pattern: Duration.TimeFormatStyle.Pattern = duration >= 3600 ? .hourMinuteSecond : .minuteSecond
                    let display = Duration.seconds(duration).formatted(.time(pattern: pattern))
                    Text("Duration \(display)")
                }
                if let dimensions = mediaMetadata?.dimensions {
                    Text("Dimensions \(dimensions.width) × \(dimensions.height)")
                }
                switch details.content {
                case .quickLook:
                    QuickLookView(url: details.url)
                case .text(let text):
                    ScrollView {
                        Text(verbatim: text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                case .image(let image):
                    Image(image, scale: 1, label: Text(details.name)).resizable().scaledToFit()
                case .pdfFirstPage(let page):
                    Text("First PDF page").font(.caption).foregroundStyle(.secondary)
                    Image(page, scale: 1, label: Text("First page of \(details.name)")).resizable().scaledToFit()
                case .unavailable(let message):
                    Text(message)
                    Spacer()
                }
            } else {
                Text("Select a file to preview.")
                Spacer()
            }
        }
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear { load(selection?.path) }
        .onChange(of: selection?.path) { load($0) }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)
            .receive(on: DispatchQueue.main)) { notification in
            guard let selection, let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL else { return }
            let mount = MountedVolumePath(volume.path)
            guard mount.contains(selection.path) || details?.volumeURL.map({ MountedVolumePath($0.path) }) == mount else { return }
            cancelLoad()
            loading = false
            error = "The volume was unmounted."
        }
        .onDisappear(perform: cancelLoad)
    }

    private func cancelLoad() {
        worker.cancel()
        mediaTask?.cancel()
        mediaTask = nil
        details = nil
        mediaMetadata = nil
    }

    private func load(_ path: Data?) {
        cancelLoad()
        error = nil
        guard let path else { loading = false; return }
        loading = true
        worker.submit(rawPath: path) { result in
            loading = false
            switch result {
            case .success(let value):
                details = value
                mediaTask = Task { @MainActor in
                    let metadata = await value.loadMediaMetadata()
                    guard !Task.isCancelled else { return }
                    mediaMetadata = metadata
                }
            case .failure(let failure):
                error = failure.localizedDescription
            }
        }
    }
}

struct QuickLookView: NSViewRepresentable {
    let url: URL
    var style: QLPreviewViewStyle = .normal

    final class Coordinator {
        var isClosed = false
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: style)!
        // Let dismantleNSView close Quick Look after SwiftUI finishes with the view.
        view.shouldCloseWithWindow = false
        if style == .compact { view.autostarts = false }
        return view
    }
    func updateNSView(_ view: QLPreviewView, context: Context) {
        guard !context.coordinator.isClosed else { return }
        if (view.previewItem as? NSURL) != url as NSURL {
            view.previewItem = url as NSURL
        }
    }

    static func dismantleNSView(_ view: QLPreviewView, coordinator: Coordinator) {
        guard !coordinator.isClosed else { return }
        coordinator.isClosed = true
        view.close()
    }
}

struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void

    func makeNSView(context: Context) -> WindowView { WindowView(onWindow: onWindow) }
    func updateNSView(_ view: WindowView, context: Context) { view.onWindow = onWindow }

    final class WindowView: NSView {
        var onWindow: (NSWindow?) -> Void
        init(onWindow: @escaping (NSWindow?) -> Void) { self.onWindow = onWindow; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let current = window
            DispatchQueue.main.async { [weak self] in self?.onWindow(current) }
        }
    }
}

private struct PathField: View {
    let paneTitle: String
    let path: String
    let editablePath: String?
    let focus: FocusState<PreviewPaneFocus.Pane?>.Binding
    let pane: PreviewPaneFocus.Pane
    let onOpen: (String) -> Void
    let onDone: () -> Void
    @State private var text = ""
    var body: some View {
        TextField("Path", text: $text, onCommit: {
            if !text.isEmpty, editablePath != nil || text != path {
                onOpen((text as NSString).expandingTildeInPath)
            }
            text = path
            onDone()
        })
            .accessibilityLabel("\(paneTitle) pane location path")
            .focused(focus, equals: pane)
            .onExitCommand { text = path; onDone() }
            .onAppear { text = path }
            .onChange(of: path) { text = $0 }
    }
}
