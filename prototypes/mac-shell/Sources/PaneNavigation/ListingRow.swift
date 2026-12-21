import Foundation

public struct ListingRow: Identifiable, Hashable, Sendable {
    enum Kind: UInt8, Sendable {
        case directory = 100 // d
        case file = 102 // f
        case unsupported = 117 // u
    }

    public let id: String
    public let path: Data
    let kind: Kind
    public let name: String
    public let rawName: Data
    public var directory: Bool { kind == .directory }
    public var supportsFileHandoff: Bool { kind != .unsupported }
}

struct ListingDecoder {
    private var partialRecord = Data()
    private var malformed = false
    var isComplete: Bool { !malformed && partialRecord.isEmpty }

    mutating func consume(_ chunk: Data) -> [ListingRow] {
        partialRecord.append(chunk)
        guard let end = partialRecord.lastIndex(of: 0) else { return [] }
        let records = partialRecord.prefix(upTo: end).split(separator: 0, omittingEmptySubsequences: false)
        let rows: [ListingRow] = records.compactMap { record in
            guard record.count > 1, let marker = record.first, let kind = ListingRow.Kind(rawValue: marker) else {
                malformed = true
                return nil
            }
            let path = Data(record.dropFirst())
            let nameBytes = path.lastIndex(of: 47).map { separator in
                Data(path[path.index(after: separator)...])
            } ?? path
            let name = String(data: nameBytes, encoding: .utf8)
                ?? "[non-UTF-8 name: \(nameBytes.map { String(format: "%02x", $0) }.joined())]"
            return ListingRow(id: path.base64EncodedString(), path: path, kind: kind,
                              name: name, rawName: nameBytes)
        }
        partialRecord.removeSubrange(...end)
        return rows
    }
}
