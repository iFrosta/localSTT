import AppKit
import ApplicationServices

struct Target {
    let app: NSRunningApplication?
    let field: AXUIElement?
    let window: AXUIElement?

    private static func element(_ app: NSRunningApplication?, _ attribute: String) -> AXUIElement? {
        guard AXIsProcessTrusted(), let app else { return nil }
        var value: CFTypeRef?
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard AXUIElementCopyAttributeValue(root, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    init() {
        app = NSWorkspace.shared.frontmostApplication
        field = Self.element(app, kAXFocusedUIElementAttribute)
        window = Self.element(app, kAXFocusedWindowAttribute)
    }

    var focused: Bool {
        guard let app, app.isActive, !app.isTerminated, let field, let window,
              let currentWindow = Self.element(app, kAXFocusedWindowAttribute),
              let currentField = Self.element(app, kAXFocusedUIElementAttribute) else { return false }
        return CFEqual(window, currentWindow) && CFEqual(field, currentField)
    }

    func copy(_ text: String) -> String {
        let board = NSPasteboard.general
        board.clearContents()
        return board.setString(text, forType: .string) ? "Copied to clipboard. Paste in the intended field." : "Clipboard unavailable."
    }

    private func post(_ key: CGKeyCode, text: String? = nil, flags: CGEventFlags = []) -> Bool {
        guard focused, let app,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = flags
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            event.postToPid(app.processIdentifier)
        }
        return true
    }

    func appendLive(_ text: String) -> Bool {
        guard focused, let field else { return false }
        return AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success
    }

    @MainActor
    func deliver(_ text: String, mode: String, timing: DeliveryTiming, keepClipboard: Bool) async throws -> String {
        try Task.checkCancellation()
        guard focused, let field else { return copy(text) }
        switch mode {
        case "paste":
            let board = NSPasteboard.general
            let previous: [NSPasteboardItem] = keepClipboard ? [] : (board.pasteboardItems ?? []).map { item in
                let duplicate = NSPasteboardItem()
                for type in item.types {
                    if let data = item.data(forType: type) { duplicate.setData(data, forType: type) }
                }
                return duplicate
            }
            board.clearContents()
            guard board.setString(text, forType: .string) else { return "Clipboard unavailable." }
            let generation = board.changeCount
            guard post(9, flags: .maskCommand) else { return "Copied to clipboard. Paste in the intended field." }
            if !keepClipboard {
                // The posted Command-V can be consumed even after the session is cancelled.
                await Self.restoreClipboard(board, generation: generation, items: previous, delay: timing.restoreDelay)
            }
        case "typewrite":
            let delay = UInt64(timing.interval * 1_000_000_000)
            for character in text {
                try Task.checkCancellation()
                guard post(0, text: String(character)) else {
                    _ = copy(text)
                    return "Typing stopped after focus changed. Full text copied."
                }
                if delay > 0 { try await Task.sleep(nanoseconds: delay) } else { await Task.yield() }
            }
        default:
            guard AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return copy(text) }
        }
        if keepClipboard && mode != "paste" { _ = copy(text) }
        return "Delivered to " + (app?.localizedName ?? "source app")
    }

    @MainActor
    static func restoreClipboard(_ board: NSPasteboard, generation: Int, items: [NSPasteboardItem],
                                 delay: TimeInterval) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                if board.changeCount == generation {
                    board.clearContents()
                    if !items.isEmpty { board.writeObjects(items) }
                }
                continuation.resume()
            }
        }
    }
}
