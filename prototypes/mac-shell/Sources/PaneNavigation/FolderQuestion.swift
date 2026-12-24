import Foundation

public enum FolderQuestion: Equatable {
    case filenames(String)
    case invoices(DateInterval)
    case explainSelection
    case organize

    public init?(text: String, now: Date = .now, calendar: Calendar = .current) {
        let command = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard command.utf8.count <= 512 else { return nil }
        let lower = command.lowercased().replacingOccurrences(of: "’", with: "'")
        let sentence = lower.trimmingCharacters(in: CharacterSet(charactersIn: ".?!"))
        let verbs = ["find", "show", "list"]
        let invoicePhrases = ["last month's invoices", "invoices from last month"]
        if verbs.contains(where: { verb in invoicePhrases.contains(where: { sentence == "\(verb) \($0)" }) }),
           let thisMonth = calendar.dateInterval(of: .month, for: now),
           let lastMonth = calendar.date(byAdding: .month, value: -1, to: thisMonth.start) {
            self = .invoices(DateInterval(start: lastMonth, end: thisMonth.start))
            return
        }
        switch sentence {
        case "explain this file", "explain the selected file", "why is this file so large":
            self = .explainSelection
        case "organize this folder", "help me organize this folder", "clean up this folder":
            self = .organize
        default:
            guard let prefix = verbs.map({ "\($0) files named " }).first(where: { lower.hasPrefix($0) }) else {
                return nil
            }
            let name = String(command.dropFirst(prefix.count))
            guard !name.isEmpty, name.utf8.count <= 255, !name.contains("/") else { return nil }
            self = .filenames(name)
        }
    }

    public func arguments(root: Data, selectedName: Data?) -> [Data]? {
        switch self {
        case .filenames(let name):
            return [Data("find".utf8), root, Data(name.utf8)]
        case .invoices(let interval):
            return [Data("find".utf8), root, Data("invoice".utf8),
                    Data(String(Int64(interval.start.timeIntervalSince1970)).utf8),
                    Data(String(Int64(interval.end.timeIntervalSince1970)).utf8)]
        case .explainSelection:
            guard let selectedName else { return nil }
            return [Data("inspect".utf8), root, selectedName]
        case .organize:
            return nil
        }
    }
}
