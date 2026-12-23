import Darwin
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
        var consumed = 0
        var hadMalformedRecord = false
        let rows = partialRecord.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> [ListingRow] in
            guard let base = bytes.baseAddress else { return [] }
            var rows: [ListingRow] = []
            while consumed < bytes.count,
                  let delimiter = memchr(base.advanced(by: consumed), 0, bytes.count - consumed) {
                let start = consumed
                let end = base.distance(to: UnsafeRawPointer(delimiter))
                consumed = end + 1
                guard end > start + 1, let kind = ListingRow.Kind(rawValue: bytes[start]) else {
                    hadMalformedRecord = true
                    continue
                }
                let pathStart = start + 1
                let pathBytes = bytes[pathStart..<end]
                let path = Data(pathBytes)
                let nameStart = pathBytes.lastIndex(of: 47).map { $0 + 1 } ?? pathStart
                let nameBytes = nameStart == pathStart ? path : Data(bytes[nameStart..<end])
                let name = String(data: nameBytes, encoding: .utf8)
                    ?? "[non-UTF-8 name: \(nameBytes.map { String(format: "%02x", $0) }.joined())]"
                rows.append(ListingRow(id: path.base64EncodedString(), path: path, kind: kind,
                                       name: name, rawName: nameBytes))
            }
            return rows
        }
        partialRecord.removeFirst(consumed)
        malformed = malformed || hadMalformedRecord
        return rows
    }
}
