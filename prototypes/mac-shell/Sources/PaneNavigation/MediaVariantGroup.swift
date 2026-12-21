import Foundation

public struct MediaVariantGroup<Pair: Identifiable & Sendable>: Identifiable, Sendable where Pair.ID == [URL] {
    public let files: [URL]
    public let pairs: [Pair]
    public var id: [URL] { files }

    static func review(pairs: [Pair], files: [URL], supportsGrouping: (Pair) -> Bool)
        -> (groups: [Self], otherPairs: [Pair]) {
        let closePairs = pairs.filter(supportsGrouping)
        let closeLinks = Set(closePairs.map { Set($0.id) })
        var available = Set(files)
        var groups: [Self] = []

        // Pairs arrive in closest-first order. Require a direct link to each existing member
        // before adding a file so weak comparisons cannot be bridged by a third file.
        for pair in closePairs where pair.id.allSatisfy(available.contains) {
            var members = pair.id
            for file in files where available.contains(file) && !members.contains(file) {
                if members.allSatisfy({ closeLinks.contains([$0, file]) }) {
                    members.append(file)
                }
            }
            available.subtract(members)
            let included = closePairs.filter { $0.id.allSatisfy(members.contains) }
            groups.append(Self(files: members, pairs: included))
        }

        let grouped = Set(groups.flatMap { $0.pairs.map(\.id) })
        return (groups, pairs.filter { !grouped.contains($0.id) })
    }
}
