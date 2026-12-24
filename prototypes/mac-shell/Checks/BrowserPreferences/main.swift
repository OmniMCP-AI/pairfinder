import Foundation
import PaneNavigation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw NSError(domain: "Browser preferences", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@MainActor
func withDefaults(_ check: (UserDefaults) throws -> Void) throws {
    let files = FileManager.default
    let directory = files.temporaryDirectory.appendingPathComponent("browser-preferences-\(UUID())", isDirectory: true)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: directory) }
    let suite = directory.appendingPathComponent("defaults").path
    guard let defaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileReadUnknown) }
    defer {
        defaults.removePersistentDomain(forName: suite)
        defaults.synchronize()
    }
    try check(defaults)
}

@MainActor
func checkExperienceAndKeyboard(defaults: UserDefaults) throws {
    let preferences = BrowserPreferences(defaults: defaults)
    try expect(preferences.experience == .standard, "Start with Standard on a clean installation.")
    try expect(preferences.keyboard == .pairFinder, "Start with the existing keyboard shortcuts.")
    try expect(Set(BrowserExperience.allCases.map(\.rowHeight)).count == 4, "Each profile has its own row density.")

    for level in [BrowserExperience.air, .standard, .pro, .max] {
        preferences.experience = level
        let reopened = BrowserPreferences(defaults: defaults)
        try expect(reopened.experience == level, "Reopen with the selected experience level.")
        try expect(reopened.keyboard == .pairFinder, "Switching experience preserves the keyboard preset.")
    }

    preferences.keyboard = .finder
    let reopened = BrowserPreferences(defaults: defaults)
    try expect(reopened.experience == .max, "Changing shortcut preset preserves the experience level.")
    try expect(reopened.keyboard.navigationAlias(for: "]") == .forward, "Finder binds Command-] to Forward.")
    try expect(BrowserKeyboard.pairFinder.navigationAlias(for: "]") == nil, "PairFinder keeps its existing bindings.")
    reopened.experience = .air
    try expect(BrowserPreferences(defaults: defaults).keyboard == .finder, "Changing experience preserves Finder shortcuts.")
}

@MainActor
func checkMenuChange(defaults: UserDefaults) throws {
    let unrelated = ["access": "approved-folder", "automation": "manual", "confirmation": "required"]
    for (key, value) in unrelated { defaults.set(value, forKey: key) }
    let preferences = BrowserPreferences(defaults: defaults)
    preferences.experience = .pro
    preferences.keyboard = .finder
    try expect(preferences.showsShare, "Share starts visible in the file context menu.")
    try expect(preferences.previewMenuChange("Skip overwrite confirmations") == nil,
               "Changing a critical confirmation is outside this menu preference.")
    try expect(preferences.previewMenuChange("Hide Share and grant file access") == nil,
               "A request containing unrelated actions is rejected.")
    let hide = try requireChange(preferences.previewMenuChange("  Hide Share from the file menu.  "))
    try expect(hide.showsShare == false && preferences.showsShare, "Preview presents the change without hiding Share.")
    preferences.apply(hide)

    let reopened = BrowserPreferences(defaults: defaults)
    try expect(!reopened.showsShare && reopened.canUndoMenuChange, "Apply persists the menu change and its undo.")
    try expect(reopened.previewMenuChange("Hide Share") == nil, "Share is already hidden.")
    reopened.undoMenuChange()
    try expect(reopened.showsShare && !reopened.canUndoMenuChange, "Undo restores the prior menu.")
    reopened.apply(try requireChange(reopened.previewMenuChange("Hide Share")))
    reopened.apply(try requireChange(reopened.previewMenuChange("Show Share in the file menu")))
    reopened.undoMenuChange()
    try expect(!reopened.showsShare, "Undo can restore a previously hidden menu entry.")
    try expect(reopened.experience == .pro && reopened.keyboard == .finder, "Editing the menu preserves both presets.")
    for (key, value) in unrelated {
        try expect(defaults.string(forKey: key) == value, "Browser settings preserve unrelated defaults.")
    }
}

private func requireChange(_ change: BrowserPreferences.MenuChange?) throws -> BrowserPreferences.MenuChange {
    guard let change else {
        throw NSError(domain: "Browser preferences", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Expected a preview for a supported menu change."])
    }
    return change
}

private func requireDefinition(kind: SelectionFieldKind, label: String) throws -> SelectionFieldDefinition {
    guard let definition = SelectionFieldDefinition(kind: kind, label: label) else { throw CocoaError(.featureUnsupported) }
    return definition
}

@MainActor
func checkLearnedField(defaults: UserDefaults) throws {
    let unrelated = ["access": "approved-folder", "confirmation": "required", "videoInspector": "spotlight"]
    for (key, value) in unrelated { defaults.set(value, forKey: key) }
    let preferences = BrowserPreferences(defaults: defaults)
    preferences.experience = .air
    preferences.keyboard = .finder
    preferences.apply(try requireChange(preferences.previewMenuChange("Hide Share")))
    try expect(preferences.selectionField(.videoDuration) == nil, "A new browser has no learned field.")
    try expect(BrowserPreferences.suggestSelectionField("Show the resolution of every file") == nil,
               "Unsupported requests do not generate a field.")
    try expect(BrowserPreferences.suggestSelectionField("Total MP4 duration") == .videoDuration,
               "Requests can identify the supported video format by its extension.")
    guard let suggestion = BrowserPreferences.suggestSelectionField("Show the total runtime of the selected clips.") else {
        throw CocoaError(.featureUnsupported)
    }
    try expect(preferences.selectionField(.videoDuration) == nil, "The suggestion does not enable the field.")
    preferences.applySelectionField(try requireDefinition(kind: suggestion, label: suggestion.title))
    let reopened = BrowserPreferences(defaults: defaults)
    try expect(reopened.selectionField(.videoDuration)?.label == "Video Duration", "Enable persists the default display name.")
    try expect(reopened.selectionField(.videoDuration)?.isEnabled == true, "Enable persists across launch.")

    reopened.applySelectionField(try requireDefinition(kind: .videoDuration, label: "Clip Runtime"))
    let afterEdit = BrowserPreferences(defaults: defaults)
    try expect(afterEdit.selectionField(.videoDuration)?.label == "Clip Runtime", "The edited title survives reopening.")
    try expect(afterEdit.canRollBackSelectionField(.videoDuration), "An edit records the previous display name.")
    afterEdit.rollbackSelectionField(.videoDuration)
    try expect(afterEdit.selectionField(.videoDuration)?.label == "Video Duration", "Rollback restores the previous display name.")

    afterEdit.setSelectionFieldEnabled(.videoDuration, false)
    let disabled = BrowserPreferences(defaults: defaults)
    try expect(disabled.selectionField(.videoDuration)?.isEnabled == false, "Disable preserves the saved field across launch.")
    disabled.setSelectionFieldEnabled(.videoDuration, true)
    try expect(disabled.selectionField(.videoDuration)?.isEnabled == true, "Enable can restore a disabled field.")
    disabled.removeSelectionField(.videoDuration)
    let removed = BrowserPreferences(defaults: defaults)
    try expect(removed.selectionField(.videoDuration) == nil && !removed.canRollBackSelectionField(.videoDuration),
               "Remove clears the field and its history.")
    try expect(removed.experience == .air && removed.keyboard == .finder && !removed.showsShare,
               "The feature lifecycle preserves the browser layout and menu preferences.")
    for (key, value) in unrelated {
        try expect(defaults.string(forKey: key) == value, "The feature lifecycle preserves grants and tool preferences.")
    }
}

@MainActor
func checkPortableField(defaults: UserDefaults) throws {
    let preferences = BrowserPreferences(defaults: defaults)
    let example = Data(#"{"format":"pairfinder.selection-video-duration.v1","label":"Clip Runtime"}"#.utf8)
    let preview = try SelectionFieldDefinition(data: example)
    try expect(preview.label == "Clip Runtime", "A supported definition supplies the preview label.")
    try expect(preferences.selectionField(.videoDuration) == nil, "Opening a definition does not enable the field.")

    let edit = try requireDefinition(kind: preview.kind, label: "  Selected Runtime  ")
    let exportedPreview = try SelectionFieldDefinition(data: edit.encoded())
    try expect(exportedPreview.kind == .videoDuration && exportedPreview.label == "Selected Runtime",
               "Sharing an edited preview preserves its kind and display name.")
    try expect(BrowserPreferences(defaults: defaults).selectionField(.videoDuration) == nil,
               "Sharing a preview does not enable the field.")
    let oversizedLabel = "e" + String(repeating: "\u{301}", count: 2_100)
    try expect(SelectionFieldDefinition(kind: .videoDuration, label: oversizedLabel) == nil,
               "A display name that cannot fit in the shared definition requires a shorter name.")

    preferences.applySelectionField(preview)
    try expect(preferences.selectionField(.videoDuration)?.label == "Clip Runtime", "Saving the preview enables the field.")
    preferences.setSelectionFieldEnabled(.videoDuration, false)
    guard let field = preferences.selectionField(.videoDuration),
          let shared = SelectionFieldDefinition(kind: .videoDuration, label: field.label) else { throw CocoaError(.featureUnsupported) }
    let roundTrip = try SelectionFieldDefinition(data: shared.encoded())
    try expect(roundTrip.kind == .videoDuration && roundTrip.label == "Clip Runtime",
               "Export preserves the duration field type and saved display name.")

    let invalid = [
        #"{"format":"pairfinder.selection-video-duration.v2","label":"Clip Runtime"}"#,
        #"{"format":"pairfinder.selection-video-duration.v1","label":"Clip Runtime","command":"ffprobe"}"#,
        #"{"format":"pairfinder.selection-video-duration.v1","label":" "}"#,
        #"{"format":"pairfinder.selection-video-duration.v1"}"#,
    ].map { Data($0.utf8) } + [example + Data(repeating: 0x20, count: 4_096)]
    for data in invalid {
        try expect((try? SelectionFieldDefinition(data: data)) == nil, "Reject unsupported or invalid definitions.")
    }
    try expect(preferences.selectionField(.videoDuration)?.isEnabled == false, "Sharing or rejecting a definition does not enable a disabled field.")

    let replacement = try SelectionFieldDefinition(data: Data(#"{"format":"pairfinder.selection-video-duration.v1","label":"Selected Video Time"}"#.utf8))
    preferences.applySelectionField(replacement)
    let reopened = BrowserPreferences(defaults: defaults)
    try expect(reopened.selectionField(.videoDuration)?.label == "Selected Video Time" && reopened.selectionField(.videoDuration)?.isEnabled == false,
               "Saving an imported edit preserves the existing field's enabled state.")
    reopened.rollbackSelectionField(.videoDuration)
    try expect(reopened.selectionField(.videoDuration)?.label == "Clip Runtime", "An imported edit can be rolled back.")
}

@MainActor
func checkIndependentSizeField(defaults: UserDefaults) throws {
    let legacy = Data(#"{"label":"Clip Runtime","isEnabled":false,"previousLabel":"Video Duration"}"#.utf8)
    defaults.set(legacy, forKey: "PairFinder.selectionDurationField")
    let preferences = BrowserPreferences(defaults: defaults)
    try expect(preferences.selectionField(.videoDuration)?.label == "Clip Runtime"
               && preferences.selectionField(.videoDuration)?.isEnabled == false
               && preferences.canRollBackSelectionField(.videoDuration),
               "Open duration settings and edit history saved by the prior version.")
    let suggestion = BrowserPreferences.suggestSelectionField("Show the total size of selected files.")
    try expect(suggestion == .fileSize, "A request for total selected file size offers the size field.")
    try expect(BrowserPreferences.suggestSelectionField("Show video dimensions and resolution") == nil,
               "A different kind of metadata remains unsupported.")
    try expect(preferences.selectionField(.fileSize) == nil, "A size suggestion requires explicit review and save.")

    let example = Data(#"{"format":"pairfinder.selection-file-size.v1","label":"Selected Bytes"}"#.utf8)
    let preview = try SelectionFieldDefinition(data: example)
    try expect(preview.kind == .fileSize && preview.label == "Selected Bytes", "Review a portable size definition before enabling.")
    try expect(preferences.selectionField(.fileSize) == nil, "Importing a definition requires explicit review and save.")
    preferences.applySelectionField(preview)
    try expect(preferences.selectionField(.fileSize)?.isEnabled == true, "Save enables the new size field.")
    preferences.setSelectionFieldEnabled(.fileSize, false)
    guard let edit = SelectionFieldDefinition(kind: .fileSize, label: "Selected File Size") else {
        throw CocoaError(.featureUnsupported)
    }
    preferences.applySelectionField(edit)
    let reopened = BrowserPreferences(defaults: defaults)
    try expect(reopened.selectionField(.fileSize)?.label == "Selected File Size"
               && reopened.selectionField(.fileSize)?.isEnabled == false, "Save a size edit without re-enabling the field.")
    reopened.rollbackSelectionField(.fileSize)
    try expect(reopened.selectionField(.fileSize)?.label == "Selected Bytes", "Roll back the size edit.")
    let roundTrip = try SelectionFieldDefinition(data: preview.encoded())
    try expect(roundTrip.kind == .fileSize && roundTrip.label == "Selected Bytes", "Export preserves size type and display name.")
    reopened.setSelectionFieldEnabled(.fileSize, true)
    try expect(reopened.selectionField(.fileSize)?.isEnabled == true
               && reopened.selectionField(.videoDuration)?.isEnabled == false, "Re-enable the size field independently.")
    reopened.removeSelectionField(.fileSize)
    try expect(BrowserPreferences(defaults: defaults).selectionField(.fileSize) == nil, "Remove clears only the size field.")
    try expect(defaults.data(forKey: "PairFinder.selectionDurationField") == legacy, "Size changes preserve legacy duration settings.")
}

@MainActor
func checkPortableCountField(defaults: UserDefaults) throws {
    let preferences = BrowserPreferences(defaults: defaults)
    let identifier = "pairfinder.selection-file-count.v1"
    try expect(BrowserPreferences.suggestSelectionField("Show the total count of selected files.")?.rawValue == identifier,
               "A request for the selected file count offers a count preview.")
    try expect(BrowserPreferences.suggestSelectionField("How many files are selected?")?.rawValue == identifier,
               "A conversational question offers the same count preview.")
    try expect(BrowserPreferences.suggestSelectionField("Count selected PDF files.") == nil,
               "The count field does not promise filtering to one file type.")
    let imported = try SelectionFieldDefinition(data: Data(#"{"format":"pairfinder.selection-file-count.v1","label":"Files in Selection"}"#.utf8))
    let preview = try SelectionFieldDefinition(data: imported.encoded())
    try expect(preview.kind.rawValue == identifier && preview.label == "Files in Selection",
               "A shared count field retains its type and name.")
    try expect(preferences.selectionField(preview.kind) == nil, "Opening a count preview leaves the field off.")
    preferences.applySelectionField(preview)
    try expect(BrowserPreferences(defaults: defaults).selectionField(preview.kind)?.isEnabled == true,
               "Explicitly enabling the count field persists across launch.")
}

do {
    try MainActor.assumeIsolated {
        try withDefaults(checkExperienceAndKeyboard)
        try withDefaults(checkMenuChange)
        try withDefaults(checkLearnedField)
        try withDefaults(checkPortableField)
        try withDefaults(checkIndependentSizeField)
        try withDefaults(checkPortableCountField)
    }
    print("Browser preferences validation passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
