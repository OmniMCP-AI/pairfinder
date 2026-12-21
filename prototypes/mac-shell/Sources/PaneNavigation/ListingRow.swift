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
    private(set) var partialRecord = Data()

    mutating func consume(_ chunk: Data) -> [ListingRow] {
        partialRecord.append(chunk)
        guard let end = partialRecord.lastIndex(of: 0) else { return [] }
        let records = partialRecord.prefix(through: end).split(separator: 0)
        let rows = records.map { record in
            let path = Data(record.dropFirst())
            let nameBytes = path.lastIndex(of: 47).map { separator in
                Data(path[path.index(after: separator)...])
            } ?? path
            let name = String(data: nameBytes, encoding: .utf8)
                ?? "[non-UTF-8 name: \(nameBytes.map { String(format: "%02x", $0) }.joined())]"
            let kind = record.first.flatMap { ListingRow.Kind(rawValue: $0) } ?? .unsupported
            return ListingRow(id: path.base64EncodedString(), path: path, kind: kind,
                              name: name, rawName: nameBytes)
        }
        partialRecord.removeSubrange(...end)
        return rows
    }
}
