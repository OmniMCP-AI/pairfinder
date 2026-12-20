import Foundation

struct LocalSpaceVolume: Identifiable {
    let id: String
    let name: String
    let url: URL

    struct Counters: Encodable {
        let capacity: UInt64
        let free: UInt64
    }

    private init?(url: URL) {
        let url = URL(fileURLWithPath: url.path, isDirectory: true)
        guard (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true,
              let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey]),
              let id = values.volumeUUIDString, !id.isEmpty else { return nil }
        self.url = url
        self.id = id
        self.name = values.volumeName ?? url.lastPathComponent
    }

    static func mounted() -> (startup: Self?, additional: [Self]) {
        let startup = Self(url: URL(fileURLWithPath: "/", isDirectory: true))
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        var seen = Set(startup.map { [$0.id] } ?? [])
        let additional = urls.compactMap(Self.init(url:)).filter { seen.insert($0.id).inserted }
        return (startup, additional.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
    }

    static func contains(_ folder: String, id: String) -> Bool {
        Self.id(containing: folder) == id
    }

    static func id(containing folder: String) -> String? {
        Self(url: URL(fileURLWithPath: folder, isDirectory: true))?.id
    }

    func counters() -> Counters? {
        // A detached mount path may belong to a different filesystem.
        guard Self(url: url)?.id == id,
              let attributes = try? FileManager.default.attributesOfFileSystem(forPath: url.path),
              let capacity = (attributes[.systemSize] as? NSNumber)?.uint64Value,
              let free = (attributes[.systemFreeSize] as? NSNumber)?.uint64Value,
              capacity > 0, free <= capacity,
              Self(url: url)?.id == id else { return nil }
        return Counters(capacity: capacity, free: free)
    }
}
