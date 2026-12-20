import Foundation

public struct ListingRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let path: Data
    public let directory: Bool
    public let name: String
    public let rawName: Data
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
            return ListingRow(id: path.base64EncodedString(), path: path, directory: record.first == 100,
                              name: name, rawName: nameBytes)
        }
        partialRecord.removeSubrange(...end)
        return rows
    }
}
