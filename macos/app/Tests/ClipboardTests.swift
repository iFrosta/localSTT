import AppKit

@main
struct ClipboardTests {
    @MainActor
    static func main() async {
        let sample = "Hello, привет 👨‍👩‍👧‍👦 e\u{301} — this is a long sentence."
        for interval in [0.0, 0.001, 0.005, 0.1] {
            let chunks = Target.bursts(sample, interval: interval)
            precondition(chunks.joined() == sample)
            precondition(chunks.allSatisfy { $0.utf16.count <= 16 })
            precondition(interval >= 0.01 ? chunks.count == sample.count : chunks.count < sample.count)
        }
        precondition(Target.copyStatus(trusted: false) == Target.denied)
        precondition(Target.copyStatus(trusted: true) == Target.changed)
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
