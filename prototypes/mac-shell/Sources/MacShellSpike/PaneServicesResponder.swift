import AppKit

final class PaneServicesResponder: NSResponder, NSServicesMenuRequestor {
    static let filenames = NSPasteboard.PasteboardType("NSFilenamesPboardType")
    var selection: () -> [URL] = { [] }
    private weak var attachedResponder: NSResponder?

    func attach(to responder: NSResponder?) {
        if attachedResponder === responder, responder?.nextResponder === self { return }
        detach()
        guard let responder else { return }
        nextResponder = responder.nextResponder
        responder.nextResponder = self
        attachedResponder = responder
    }

    func detach() {
        if attachedResponder?.nextResponder === self { attachedResponder?.nextResponder = nextResponder }
        attachedResponder = nil
        nextResponder = nil
    }

    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?
    ) -> Any? {
        if returnType?.rawValue.isEmpty ?? true, let sendType, supports(sendType, urls: selection()) {
            return self
        }
        return super.validRequestor(forSendType: sendType, returnType: returnType)
    }

    func writeSelection(to pasteboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let urls = selection()
        if types.contains(.fileURL), supports(.fileURL, urls: urls) {
            return FinderTransfer.write(urls, to: pasteboard)
        }
        if types.contains(Self.filenames), let names = legacyNames(urls) {
            pasteboard.clearContents()
            pasteboard.declareTypes([Self.filenames], owner: nil)
            return pasteboard.setPropertyList(names, forType: Self.filenames)
        }
        return false
    }

    private func supports(_ type: NSPasteboard.PasteboardType, urls: [URL]) -> Bool {
        if type == .fileURL { return !urls.isEmpty && urls.allSatisfy { FinderTransfer.path(for: $0) != nil } }
        return type == Self.filenames && legacyNames(urls) != nil
    }

    private func legacyNames(_ urls: [URL]) -> [String]? {
        guard !urls.isEmpty else { return nil }
        var result: [String] = []
        for url in urls {
            guard let path = FinderTransfer.path(for: url), let name = String(data: path, encoding: .utf8) else { return nil }
            result.append(name)
        }
        return result
    }
}
