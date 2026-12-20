import Combine
import Foundation

enum BrowserExperience: String, CaseIterable {
    case air = "Air"
    case standard = "Standard"
    case pro = "Pro"
    case max = "Max"

    var rowHeight: CGFloat {
        switch self {
        case .air: return 28
        case .standard: return 22
        case .pro: return 20
        case .max: return 18
        }
    }
}

enum BrowserKeyboard: String, CaseIterable {
    case pairFinder = "PairFinder"
    case finder = "Finder"

    enum Navigation {
        case back, forward
    }

    func navigationAlias(for commandCharacter: String?) -> Navigation? {
        guard self == .finder else { return nil }
        switch commandCharacter {
        case "[": return .back
        case "]": return .forward
        default: return nil
        }
    }
}

struct SelectionDurationDefinition {
    static let maximumFileSize = 4_096
    private static let format = "pairfinder.selection-video-duration.v1"

    let label: String

    init?(label: String) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= BrowserPreferences.SelectionDurationField.maximumLabelLength else { return nil }
        self.label = label
    }

    init(data: Data) throws {
        guard data.count <= Self.maximumFileSize else { throw Failure.tooLarge }
        guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              fields.count == 2, let format = fields["format"], let label = fields["label"] else { throw Failure.invalidFile }
        guard format == Self.format else { throw Failure.unsupportedFormat }
        guard let definition = Self(label: label) else { throw Failure.invalidLabel }
        self = definition
    }

    func encoded() throws -> Data {
        let data = try JSONSerialization.data(withJSONObject: ["format": Self.format, "label": label],
                                              options: [.prettyPrinted, .sortedKeys])
        guard data.count <= Self.maximumFileSize else { throw Failure.tooLarge }
        return data
    }

    private enum Failure: LocalizedError {
        case tooLarge, invalidFile, unsupportedFormat, invalidLabel

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "Status-field definitions must fit in 4 KB."
            case .invalidFile: return "Choose a PairFinder status-field definition exported as JSON."
            case .unsupportedFormat: return "Choose a version 1 video-duration status-field definition."
            case .invalidLabel: return "The status field needs a display name of 1 to \(BrowserPreferences.SelectionDurationField.maximumLabelLength) characters."
            }
        }
    }
}

@MainActor
final class BrowserPreferences: ObservableObject {
    struct SelectionDurationField: Codable {
        static let maximumLabelLength = 60

        fileprivate(set) var label: String
        fileprivate(set) var isEnabled: Bool
        fileprivate var previousLabel: String?
    }

    struct MenuChange {
        let showsShare: Bool

        fileprivate init(showsShare: Bool) {
            self.showsShare = showsShare
        }
    }

    private enum ShareMenuState: String {
        case shown, hidden, shownWithUndo, hiddenWithUndo
    }

    private static let experienceKey = "PairFinder.browserExperience"
    private static let keyboardKey = "PairFinder.browserKeyboard"
    private static let shareMenuKey = "PairFinder.shareMenu"
    private static let selectionDurationKey = "PairFinder.selectionDurationField"
    private let defaults: UserDefaults

    @Published var experience: BrowserExperience {
        didSet { defaults.set(experience.rawValue, forKey: Self.experienceKey) }
    }
    @Published var keyboard: BrowserKeyboard {
        didSet { defaults.set(keyboard.rawValue, forKey: Self.keyboardKey) }
    }
    @Published private var shareMenu: ShareMenuState {
        didSet { defaults.set(shareMenu.rawValue, forKey: Self.shareMenuKey) }
    }
    @Published private(set) var selectionDurationField: SelectionDurationField? {
        didSet {
            if let field = selectionDurationField, let data = try? JSONEncoder().encode(field) {
                defaults.set(data, forKey: Self.selectionDurationKey)
            } else {
                defaults.removeObject(forKey: Self.selectionDurationKey)
            }
        }
    }

    var showsShare: Bool { shareMenu == .shown || shareMenu == .shownWithUndo }
    var canUndoMenuChange: Bool { shareMenu == .shownWithUndo || shareMenu == .hiddenWithUndo }
    var canRollBackSelectionDuration: Bool { selectionDurationField?.previousLabel != nil }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        experience = defaults.string(forKey: Self.experienceKey).flatMap(BrowserExperience.init(rawValue:)) ?? .standard
        keyboard = defaults.string(forKey: Self.keyboardKey).flatMap(BrowserKeyboard.init(rawValue:)) ?? .pairFinder
        shareMenu = defaults.string(forKey: Self.shareMenuKey).flatMap(ShareMenuState.init(rawValue:)) ?? .shown
        if let data = defaults.data(forKey: Self.selectionDurationKey) {
            selectionDurationField = try? JSONDecoder().decode(SelectionDurationField.self, from: data)
        }
    }

    func previewMenuChange(_ request: String) -> MenuChange? {
        let words = request.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?…")).lowercased()
        let show: Bool
        switch words {
        case "hide share", "hide share from the file menu", "hide share from the context menu",
             "remove share from the file menu":
            show = false
        case "show share", "show share in the file menu", "show share in the context menu",
             "add share to the file menu":
            show = true
        default:
            return nil
        }
        guard show != showsShare else { return nil }
        return MenuChange(showsShare: show)
    }

    func apply(_ change: MenuChange) {
        guard change.showsShare != showsShare else { return }
        shareMenu = change.showsShare ? .shownWithUndo : .hiddenWithUndo
    }

    func undoMenuChange() {
        guard canUndoMenuChange else { return }
        shareMenu = showsShare ? .hidden : .shown
    }

    static func suggestSelectionDuration(_ description: String) -> String? {
        let words = Set(description.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        guard !words.isDisjoint(with: ["duration", "runtime", "length"]),
              !words.isDisjoint(with: ["video", "videos", "clip", "clips", "footage", "mp4", "m4v", "mov"]),
              !words.isDisjoint(with: ["selection", "selected", "total", "status"])
        else { return nil }
        return "Video Duration"
    }

    func applySelectionDuration(_ label: String) {
        guard let label = SelectionDurationDefinition(label: label)?.label,
              label != selectionDurationField?.label
        else { return }
        selectionDurationField = SelectionDurationField(
            label: label, isEnabled: selectionDurationField?.isEnabled ?? true, previousLabel: selectionDurationField?.label
        )
    }

    func rollbackSelectionDuration() {
        guard var field = selectionDurationField, let previousLabel = field.previousLabel else { return }
        field.label = previousLabel
        field.previousLabel = nil
        selectionDurationField = field
    }

    func setSelectionDurationEnabled(_ enabled: Bool) {
        selectionDurationField?.isEnabled = enabled
    }

    func removeSelectionDuration() {
        selectionDurationField = nil
    }
}
