import AppKit

func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !value() { fatalError(message) }
}

func mustFail(_ operation: () throws -> Void) {
    do { try operation(); fatalError("Expected operation to fail") } catch { }
}

let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let store = EvaluationStore(directory: root)
let source = root.appendingPathComponent("synthetic.wav")
let folder = root.appendingPathComponent("eval")
try check(store.list().isEmpty, "A fresh store should be empty")
try check(!FileManager.default.fileExists(atPath: folder.path), "Listing created a directory")
try check(EvaluationStore.defaultKeep == 50, "Unexpected default retention")
let metadata: [String: Any] = ["text": "первый", "model": "test", "language": "ru", "live": true]
let checked = try store.save(wav: source, info: metadata, keep: 2)
let unchecked = try store.save(wav: source, info: metadata, keep: 2)
try store.confirm(id: checked, text: "earlier")
try store.confirm(id: checked, text: "  Тест audio\n")
let newest = try store.save(wav: source, info: metadata, keep: 1)
let rows = try store.list()
try check(rows.map(\.id) == [newest, checked], "Age or retention incorrect")
try check(rows.last?.reference == "Тест audio", "Reference update or Unicode failed")
for ext in [".wav", ".json", ".ref.txt"] {
    try check(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(unchecked + ext).path),
              "Pruning left a file")
}
mustFail { try store.confirm(id: unchecked, text: "stale") }
mustFail { try store.delete(id: "../synthetic") }
mustFail { try store.save(wav: source, info: ["bad": Date()]) }
let bad = root.appendingPathComponent("invalid.wav")
try Data(repeating: 0, count: 44).write(to: bad)
mustFail { try store.save(wav: bad, info: [:]) }
try store.confirm(id: newest, text: "remove")
try store.delete(id: newest)
try check(FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() ==
          [checked + ".json", checked + ".ref.txt", checked + ".wav"], "Incomplete deletion")

// Exercise both pane languages in an isolated process without opening a window.
func descendants<T: NSView>(_ view: NSView, of type: T.Type) -> [T] {
    view.subviews.flatMap { child in
        [child as? T].compactMap { $0 } + descendants(child, of: type)
    }
}

_ = NSApplication.shared
for russian in [false, true] {
    let pane = EvaluationPane(store: store, russian: russian)
    pane.frame = NSRect(x: 0, y: 0, width: 500, height: 240)
    pane.layoutSubtreeIfNeeded()
    let picker = descendants(pane, of: NSPopUpButton.self).first!
    try check(picker.selectedItem?.title == "✓ " + checked, "Confirmed status missing")
    let editor = descendants(pane, of: NSTextView.self).first!
    try check(editor.string == "Тест audio", "Wrong transcript in pane")
    let confirm = descendants(pane, of: NSButton.self).first {
        $0.title == (russian ? "Подтвердить текст" : "Confirm text")
    }!
    editor.string = "Тест audio "
    confirm.performClick(nil)
    try check(editor.string == "Тест audio", "Confirm failed to refresh the reference")
}
