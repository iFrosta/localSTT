import AppKit

@main
struct ClipboardTests {
    @MainActor
    static func main() async {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let original = NSPasteboardItem()
        original.setString("Before dictation", forType: .string)

        for copyAgain in [false, true] {
            board.clearContents()
            board.setString("Dictated text", forType: .string)
            let generation = board.changeCount
            let clock = ProcessInfo.processInfo
            let started = clock.systemUptime
            let restore = Task {
                await Target.restoreClipboard(board, generation: generation, items: [original], delay: 0.1)
            }
            restore.cancel()
            if copyAgain {
                board.clearContents()
                board.setString("New manual copy", forType: .string)
            }
            await restore.value
            precondition(clock.systemUptime - started >= 0.095)
            precondition(board.string(forType: .string) == (copyAgain ? "New manual copy" : "Before dictation"))
        }
        print("PASS: delayed clipboard restore after cancellation respects newer copies.")
    }
}
