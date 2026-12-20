import Foundation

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

@MainActor
func checkLearnedField(defaults: UserDefaults) throws {
    let unrelated = ["access": "approved-folder", "confirmation": "required", "videoInspector": "spotlight"]
    for (key, value) in unrelated { defaults.set(value, forKey: key) }
    let preferences = BrowserPreferences(defaults: defaults)
    preferences.experience = .air
    preferences.keyboard = .finder
    preferences.apply(try requireChange(preferences.previewMenuChange("Hide Share")))
    try expect(preferences.selectionDurationField == nil, "A new browser has no learned field.")
    try expect(BrowserPreferences.suggestSelectionDuration("Show the resolution of every file") == nil,
               "Unsupported requests do not generate a field.")
    try expect(BrowserPreferences.suggestSelectionDuration("Total MP4 duration") == "Video Duration",
               "Requests can identify the supported video format by its extension.")
    guard let suggestion = BrowserPreferences.suggestSelectionDuration("Show the total runtime of the selected clips.") else {
        throw CocoaError(.featureUnsupported)
    }
    try expect(preferences.selectionDurationField == nil, "The suggestion does not enable the field.")
    preferences.applySelectionDuration(suggestion)
    let reopened = BrowserPreferences(defaults: defaults)
    try expect(reopened.selectionDurationField?.label == "Video Duration", "Enable persists the default display name.")
    try expect(reopened.selectionDurationField?.isEnabled == true, "Enable persists across launch.")

    reopened.applySelectionDuration("Clip Runtime")
    let afterEdit = BrowserPreferences(defaults: defaults)
    try expect(afterEdit.selectionDurationField?.label == "Clip Runtime", "The edited title survives reopening.")
    try expect(afterEdit.canRollBackSelectionDuration, "An edit records the previous display name.")
    afterEdit.rollbackSelectionDuration()
    try expect(afterEdit.selectionDurationField?.label == "Video Duration", "Rollback restores the previous display name.")

    afterEdit.setSelectionDurationEnabled(false)
    let disabled = BrowserPreferences(defaults: defaults)
    try expect(disabled.selectionDurationField?.isEnabled == false, "Disable preserves the saved field across launch.")
    disabled.setSelectionDurationEnabled(true)
    try expect(disabled.selectionDurationField?.isEnabled == true, "Enable can restore a disabled field.")
    disabled.removeSelectionDuration()
    let removed = BrowserPreferences(defaults: defaults)
    try expect(removed.selectionDurationField == nil && !removed.canRollBackSelectionDuration,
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
    let preview = try SelectionDurationDefinition(data: example)
    try expect(preview.label == "Clip Runtime", "A supported definition supplies the preview label.")
    try expect(preferences.selectionDurationField == nil, "Opening a definition does not enable the field.")

    preferences.applySelectionDuration(preview.label)
    try expect(preferences.selectionDurationField?.label == "Clip Runtime", "Saving the preview enables the field.")
    preferences.setSelectionDurationEnabled(false)
    guard let field = preferences.selectionDurationField,
          let shared = SelectionDurationDefinition(label: field.label) else { throw CocoaError(.featureUnsupported) }
    let roundTrip = try SelectionDurationDefinition(data: shared.encoded())
    try expect(roundTrip.label == "Clip Runtime", "Export preserves the saved display name.")

    let invalid = [
        #"{"format":"pairfinder.selection-video-duration.v2","label":"Clip Runtime"}"#,
        #"{"format":"pairfinder.selection-video-duration.v1","label":"Clip Runtime","command":"ffprobe"}"#,
        #"{"format":"pairfinder.selection-video-duration.v1","label":" "}"#,
        #"{"format":"pairfinder.selection-video-duration.v1"}"#,
    ].map { Data($0.utf8) } + [example + Data(repeating: 0x20, count: 4_096)]
    for data in invalid {
        try expect((try? SelectionDurationDefinition(data: data)) == nil, "Reject unsupported or invalid definitions.")
    }
    try expect(preferences.selectionDurationField?.isEnabled == false, "Sharing or rejecting a definition does not enable a disabled field.")

    let replacement = try SelectionDurationDefinition(data: Data(#"{"format":"pairfinder.selection-video-duration.v1","label":"Selected Video Time"}"#.utf8))
    preferences.applySelectionDuration(replacement.label)
    let reopened = BrowserPreferences(defaults: defaults)
    try expect(reopened.selectionDurationField?.label == "Selected Video Time" && reopened.selectionDurationField?.isEnabled == false,
               "Saving an imported edit preserves the existing field's enabled state.")
    reopened.rollbackSelectionDuration()
    try expect(reopened.selectionDurationField?.label == "Clip Runtime", "An imported edit can be rolled back.")
}

do {
    try MainActor.assumeIsolated {
        try withDefaults(checkExperienceAndKeyboard)
        try withDefaults(checkMenuChange)
        try withDefaults(checkLearnedField)
        try withDefaults(checkPortableField)
    }
    print("Browser preferences validation passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
