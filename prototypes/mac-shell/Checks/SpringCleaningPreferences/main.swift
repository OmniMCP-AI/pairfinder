import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw NSError(domain: "Spring Cleaning preferences", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

func fixture() throws {
    let files = FileManager.default
    let fixture = files.temporaryDirectory.appendingPathComponent("cleaning-preferences-\(UUID())", isDirectory: true)
    try files.createDirectory(at: fixture, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: fixture) }
    let suite = fixture.appendingPathComponent("defaults").path
    guard let defaults = UserDefaults(suiteName: suite),
          let reopenedDefaults = UserDefaults(suiteName: suite) else { throw CocoaError(.fileReadUnknown) }
    defer {
        defaults.removePersistentDomain(forName: suite)
        defaults.synchronize()
    }
    let clients = fixture.appendingPathComponent("clients")
    let acme = clients.appendingPathComponent("Acme")
    let otherClients = fixture.appendingPathComponent("clients-other")
    try files.createDirectory(at: acme, withIntermediateDirectories: true)
    try files.createDirectory(at: otherClients, withIntermediateDirectories: false)
    guard let folder = SpringCleaningPreferences.canonicalScope(for: Data(clients.path.utf8)),
          let child = SpringCleaningPreferences.canonicalScope(for: Data(acme.path.utf8)),
          let sibling = SpringCleaningPreferences.canonicalScope(for: Data(otherClients.path.utf8)) else {
        throw CocoaError(.fileReadUnknown)
    }
    let first = UUID()
    let second = UUID()
    let store = SpringCleaningPreferences(defaults: defaults)

    store.observe(.customer, in: folder, visit: first)
    store.observe(.customer, in: folder, visit: first)
    try expect(store.suggestion(in: folder, visit: first) == nil, "One review should not count as a repeated correction.")
    store.remember(.customer, in: folder, visit: first)
    try expect(store.preference(for: folder) == nil, "Remember requires a current offer.")

    let reopened = SpringCleaningPreferences(defaults: reopenedDefaults)
    let reverted = Data("/fixtures/reverted".utf8)
    store.observe(.customer, in: reverted, visit: first)
    store.observe(.together, in: reverted, visit: first)
    reopened.observe(.customer, in: reverted, visit: second)
    try expect(reopened.suggestion(in: reverted, visit: second) == nil, "Reverting a correction should remove its evidence.")

    reopened.observe(.customer, in: folder, visit: second)
    try expect(reopened.suggestion(in: folder, visit: second) == .customer, "A repeated correction should offer to remember it.")
    try expect(reopened.preference(for: folder) == nil, "An offer should leave the default in place.")
    reopened.remember(.customer, in: folder, visit: second)
    try expect(store.preference(for: folder)?.grouping == .customer, "Remember should persist the confirmed grouping.")

    try expect(store.preference(for: child)?.folder == folder, "A reviewed child should inherit from its parent.")
    try expect(store.preference(for: sibling) == nil, "An unrelated folder with the same prefix should stay independent.")
    let shortcut = clients.appendingPathComponent("shortcut")
    try files.createSymbolicLink(at: shortcut, withDestinationURL: otherClients)
    let linkedScope = SpringCleaningPreferences.canonicalScope(for: Data(shortcut.path.utf8))
    try expect(linkedScope == sibling, "A link should not make an outside location inherit the lexical parent's preference.")
    let firstChildReview = UUID()
    let secondChildReview = UUID()
    store.observe(.together, in: child, visit: firstChildReview)
    store.observe(.together, in: child, visit: secondChildReview)
    store.remember(.together, in: child, visit: secondChildReview)
    try expect(reopened.preference(for: child)?.grouping == .together, "An approved child preference should override its ancestor.")
    store.forget(at: child)
    try expect(reopened.preference(for: child)?.grouping == .customer, "Forgetting the child's choice should restore inheritance.")
    store.edit(.together, at: folder)
    try expect(reopened.saved.first?.grouping == .together, "The memory inspector should reflect edits.")

    store.observe(.customer, in: sibling, visit: first)
    store.observe(.customer, in: sibling, visit: second)
    store.decline(.customer, in: sibling, visit: second)
    reopened.observe(.customer, in: sibling, visit: UUID())
    let afterDecline = UUID()
    reopened.observe(.customer, in: sibling, visit: afterDecline)
    try expect(reopened.suggestion(in: sibling, visit: afterDecline) == nil, "Dismissal should persist across reviews.")

    let unrelated = Data("/fixtures/other".utf8)
    reopened.observe(.customer, in: unrelated, visit: first)
    store.offersEnabled = false
    reopened.observe(.customer, in: unrelated, visit: second)
    try expect(reopened.suggestion(in: unrelated, visit: second) == nil, "Opting out should disable offers.")
    try expect(reopened.preference(for: folder)?.grouping == .together, "Opting out should preserve confirmed choices.")
    reopened.offersEnabled = true
    reopened.observe(.customer, in: unrelated, visit: second)
    try expect(reopened.suggestion(in: unrelated, visit: second) == nil, "Opting out should clear unconfirmed corrections.")

    let recurring = Data("/fixtures/recurring-workflow".utf8)
    try expect(!store.workflowOffersEnabled, "Workflow suggestions should require opt-in.")
    store.workflowOffersEnabled = true
    store.observe(.customer, in: recurring, visit: first)
    store.observe(.customer, in: recurring, visit: first)
    try expect(store.workflowSuggestion(in: recurring, visit: first) == nil, "A single corrected review should not offer a workflow.")
    reopened.observe(.customer, in: recurring, visit: second)
    try expect(reopened.workflowSuggestion(in: recurring, visit: second) == .customer,
               "A repeated correction should offer to save a workflow.")
    reopened.remember(.customer, in: recurring, visit: second)
    try expect(reopened.workflowSuggestion(in: recurring, visit: second) == .customer,
               "Remembering the local grouping should leave the portable workflow offer available.")
    reopened.dismissWorkflowSuggestion(.customer, in: recurring, visit: second)
    try expect(store.workflowSuggestion(in: recurring, visit: second) == nil, "Workflow dismissal should take effect immediately.")
    store.forget(at: recurring)
    let third = UUID(), fourth = UUID()
    store.observe(.customer, in: recurring, visit: third)
    reopened.observe(.customer, in: recurring, visit: fourth)
    try expect(reopened.workflowSuggestion(in: recurring, visit: fourth) == nil,
               "Workflow dismissal should survive reopening and forgetting the grouping.")
    try expect(reopened.suggestion(in: recurring, visit: fourth) == .customer,
               "Dismissing a workflow should leave the local grouping offer available.")

    reopened.resetSuggestions()
    try expect(reopened.preference(for: folder)?.grouping == .together,
               "Resetting suggestions should keep confirmed preferences.")
    reopened.observe(.customer, in: recurring, visit: first)
    try expect(reopened.workflowSuggestion(in: recurring, visit: first) == nil,
               "Resetting suggestions should clear past corrections.")
    store.observe(.customer, in: recurring, visit: second)
    try expect(store.workflowSuggestion(in: recurring, visit: second) == .customer,
               "Corrections after reset should offer the previously dismissed workflow.")
    store.workflowOffersEnabled = false
    try expect(reopened.workflowSuggestion(in: recurring, visit: second) == nil, "Opting out should hide pending workflow offers.")
    try expect(reopened.suggestion(in: recurring, visit: second) == .customer,
               "Opting out of workflow offers should preserve the local grouping suggestion.")

    let remembered = Data("/fixtures/remembered-workflow".utf8)
    store.observe(.customer, in: remembered, visit: first)
    store.observe(.customer, in: remembered, visit: second)
    store.remember(.customer, in: remembered, visit: second)
    store.workflowOffersEnabled = true

    let firstUse = UUID(), secondUse = UUID()
    store.observe(.customer, in: remembered, visit: firstUse, isCorrection: false)
    store.observe(.customer, in: remembered, visit: firstUse, isCorrection: false)
    try expect(store.workflowSuggestion(in: remembered, visit: firstUse) == nil,
               "Refreshing one review with a remembered grouping should not count twice.")
    reopened.observe(.customer, in: remembered, visit: secondUse, isCorrection: false)
    try expect(reopened.workflowSuggestion(in: remembered, visit: secondUse) == .customer,
               "Using a remembered grouping on a second visit should offer to save the workflow.")
    try expect(reopened.suggestion(in: remembered, visit: secondUse) == nil,
               "Using the remembered grouping should not ask to remember it again.")
    store.workflowOffersEnabled = false
    store.workflowOffersEnabled = true
    let afterOptOut = UUID(), nextUse = UUID()
    reopened.observe(.customer, in: remembered, visit: afterOptOut, isCorrection: false)
    try expect(reopened.workflowSuggestion(in: remembered, visit: afterOptOut) == nil,
               "Opting out should clear past use of a remembered workflow.")
    reopened.observe(.customer, in: remembered, visit: nextUse, isCorrection: false)
    reopened.dismissWorkflowSuggestion(.customer, in: remembered, visit: nextUse)
    store.observe(.customer, in: remembered, visit: firstUse, isCorrection: false)
    store.observe(.customer, in: remembered, visit: secondUse, isCorrection: false)
    try expect(store.workflowSuggestion(in: remembered, visit: secondUse) == nil,
               "A dismissed workflow should stay quiet when the remembered grouping is used again.")

    let builtIn = Data("/fixtures/built-in-grouping".utf8)
    store.observe(.together, in: builtIn, visit: firstUse, isCorrection: false)
    store.observe(.together, in: builtIn, visit: secondUse, isCorrection: false)
    try expect(store.workflowSuggestion(in: builtIn, visit: secondUse) == nil,
               "Using the built-in default should not trigger an offer to save a workflow.")
}

do {
    try fixture()
    print("Spring Cleaning preferences validation passed")
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
