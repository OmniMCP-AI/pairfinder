import Combine
import Foundation
import PaneNavigation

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

extension SelectionFieldKind {
    var title: String {
        switch self {
        case .videoDuration: return "Video Duration"
        case .fileSize: return "Selected File Size"
        case .fileCount: return "Selected File Count"
        }
    }

    fileprivate var preferencesKey: String {
        switch self {
        case .videoDuration: return "PairFinder.selectionDurationField"
        case .fileSize: return "PairFinder.selectionFileSizeField"
        case .fileCount: return "PairFinder.selectionFileCountField"
        }
    }
}

struct SelectionFieldDefinition {
    static let maximumFileSize = 4_096
    static let maximumLabelLength = 60

    let kind: SelectionFieldKind
    let label: String
    private let portableData: Data

    init?(kind: SelectionFieldKind, label: String) {
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty, label.count <= Self.maximumLabelLength,
              let data = try? JSONSerialization.data(withJSONObject: ["format": kind.rawValue, "label": label],
                                                      options: [.prettyPrinted, .sortedKeys]),
              data.count <= Self.maximumFileSize else { return nil }
        self.kind = kind
        self.label = label
        portableData = data
    }

    init(data: Data) throws {
        guard data.count <= Self.maximumFileSize else { throw Failure.tooLarge }
        guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: String],
              fields.count == 2, let format = fields["format"], let label = fields["label"] else { throw Failure.invalidFile }
        guard let kind = SelectionFieldKind(rawValue: format) else { throw Failure.unsupportedFormat }
        guard let definition = Self(kind: kind, label: label) else { throw Failure.invalidLabel }
        self = definition
    }

    func encoded() -> Data { portableData }

    private enum Failure: LocalizedError {
        case tooLarge, invalidFile, unsupportedFormat, invalidLabel

        var errorDescription: String? {
            switch self {
            case .tooLarge: return "Status-field definitions must fit in 4 KB."
            case .invalidFile: return "Choose a PairFinder status-field definition exported as JSON."
            case .unsupportedFormat: return "Choose a version 1 definition for a supported status field."
            case .invalidLabel: return "Use a display name of 1 to \(SelectionFieldDefinition.maximumLabelLength) characters that fits in the 4 KB definition."
            }
        }
    }
}

@MainActor
final class BrowserPreferences: ObservableObject {
    struct SelectionField: Codable {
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
    @Published private var selectionFields: [SelectionFieldKind: SelectionField] = [:]

    var showsShare: Bool { shareMenu == .shown || shareMenu == .shownWithUndo }
    var canUndoMenuChange: Bool { shareMenu == .shownWithUndo || shareMenu == .hiddenWithUndo }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        experience = defaults.string(forKey: Self.experienceKey).flatMap(BrowserExperience.init(rawValue:)) ?? .standard
        keyboard = defaults.string(forKey: Self.keyboardKey).flatMap(BrowserKeyboard.init(rawValue:)) ?? .pairFinder
        shareMenu = defaults.string(forKey: Self.shareMenuKey).flatMap(ShareMenuState.init(rawValue:)) ?? .shown
        for kind in SelectionFieldKind.allCases {
            if let data = defaults.data(forKey: kind.preferencesKey) {
                selectionFields[kind] = try? JSONDecoder().decode(SelectionField.self, from: data)
            }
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

    static func suggestSelectionField(_ description: String) -> SelectionFieldKind? {
        let tokens = description.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let words = Set(tokens.map(String.init))
        let videoWords = ["video", "videos", "clip", "clips", "footage", "mp4", "m4v", "mov"]
        let mentionsVideo = !words.isDisjoint(with: videoWords)
        let duration = mentionsVideo && !words.isDisjoint(with: ["duration", "runtime", "length"])
            && !words.isDisjoint(with: ["selection", "selected", "total", "status"])
        let size = !words.isDisjoint(with: ["size", "sizes", "bytes"])
            && !words.isDisjoint(with: ["selection", "selected"])
            && (mentionsVideo || !words.isDisjoint(with: ["file", "files", "items"]))
        let request = tokens.joined(separator: " ")
        let count = request.wholeMatch(of: #/(?:(?:show(?: me)?|display|what is) )?(?:the )?(?:total )?(?:count|number) of (?:the )?selected (?:regular )?files/#) != nil
            || request.wholeMatch(of: #/count (?:the )?selected (?:regular )?files/#) != nil
            || request.wholeMatch(of: #/how many (?:regular )?files are selected/#) != nil
            || request.wholeMatch(of: #/(?:(?:show(?: me)?|display) )?(?:the )?selected (?:regular )?file count/#) != nil
        switch (duration, size, count) {
        case (true, false, false): return .videoDuration
        case (false, true, false): return .fileSize
        case (false, false, true): return .fileCount
        default: return nil
        }
    }

    func selectionField(_ kind: SelectionFieldKind) -> SelectionField? { selectionFields[kind] }

    func canRollBackSelectionField(_ kind: SelectionFieldKind) -> Bool {
        selectionFields[kind]?.previousLabel != nil
    }

    func applySelectionField(_ definition: SelectionFieldDefinition) {
        let field = selectionFields[definition.kind]
        guard definition.label != field?.label else { return }
        saveSelectionField(
            SelectionField(label: definition.label, isEnabled: field?.isEnabled ?? true, previousLabel: field?.label),
            kind: definition.kind
        )
    }

    func rollbackSelectionField(_ kind: SelectionFieldKind) {
        guard var field = selectionFields[kind], let previousLabel = field.previousLabel else { return }
        field.label = previousLabel
        field.previousLabel = nil
        saveSelectionField(field, kind: kind)
    }

    func setSelectionFieldEnabled(_ kind: SelectionFieldKind, _ enabled: Bool) {
        guard var field = selectionFields[kind], field.isEnabled != enabled else { return }
        field.isEnabled = enabled
        saveSelectionField(field, kind: kind)
    }

    func removeSelectionField(_ kind: SelectionFieldKind) {
        selectionFields[kind] = nil
        defaults.removeObject(forKey: kind.preferencesKey)
    }

    private func saveSelectionField(_ field: SelectionField, kind: SelectionFieldKind) {
        guard let data = try? JSONEncoder().encode(field) else { return }
        defaults.set(data, forKey: kind.preferencesKey)
        selectionFields[kind] = field
    }
}
