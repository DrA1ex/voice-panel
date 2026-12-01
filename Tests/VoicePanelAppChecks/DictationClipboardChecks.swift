import AppKit
import Foundation

private enum ClipboardCheckFailure: Error {
    case failed(String)
}

@MainActor
private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw ClipboardCheckFailure.failed(message) }
}

@main
struct DictationClipboardChecks {
    @MainActor
    static func main() throws {
        // Use an isolated named native pasteboard, never the user's general one.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let first = NSPasteboardItem()
        try require(first.setString("original text", forType: .string), "could not prepare text")
        let rtf = Data("{\\rtf1 original text}".utf8)
        try require(first.setData(rtf, forType: .rtf), "could not prepare RTF")

        let second = NSPasteboardItem()
        let binaryType = NSPasteboard.PasteboardType("dev.voicepanel.test.binary")
        let binary = Data([0, 1, 128, 255])
        try require(second.setData(binary, forType: binaryType), "could not prepare binary representation")
        let file = URL(fileURLWithPath: "/tmp/voicepanel-test.txt").absoluteString
        try require(second.setString(file, forType: .fileURL), "could not prepare file URL")
        board.clearContents()
        try require(board.writeObjects([first, second]), "could not write multiple items")
        guard let original = DictationDeliveryService.capture(board) else {
            throw ClipboardCheckFailure.failed("could not capture native clipboard")
        }
        try require(original.count == 2, "native item count changed")

        board.clearContents()
        try require(board.setString("dictation", forType: .string), "could not simulate paste")
        DictationDeliveryService.restoreSnapshot(
            original, on: board, expectedChangeCount: board.changeCount, fallback: nil
        )
        try require(DictationDeliveryService.capture(board) == original, "native multi-item clipboard changed")
        print("PASS native clipboard round trip preserves ordered items and text/RTF/file/binary data")

        board.clearContents()
        try require(board.setString("dictation", forType: .string), "could not simulate second paste")
        let insertedCount = board.changeCount
        board.clearContents()
        try require(board.setString("external copy", forType: .string), "could not simulate external copy")
        DictationDeliveryService.restoreSnapshot(
            original, on: board, expectedChangeCount: insertedCount, fallback: nil
        )
        try require(board.string(forType: .string) == "external copy", "restoration replaced an external copy")
        print("PASS native clipboard restoration leaves later external copy unchanged")

        board.clearContents()
        guard let empty = DictationDeliveryService.capture(board), empty.isEmpty else {
            throw ClipboardCheckFailure.failed("empty clipboard should be a valid snapshot")
        }
        try require(board.setString("dictation", forType: .string), "could not simulate paste over empty clipboard")
        DictationDeliveryService.restoreSnapshot(
            empty, on: board, expectedChangeCount: board.changeCount, fallback: nil
        )
        try require(DictationDeliveryService.capture(board) == empty, "empty clipboard did not restore")
        print("PASS native clipboard restores an initially empty board")

        let limited = NSPasteboardItem()
        try require(limited.setData(Data([1, 2, 3]), forType: binaryType), "could not prepare first binary item")
        let another = NSPasteboardItem()
        try require(another.setData(Data([4, 5, 6]), forType: binaryType), "could not prepare second binary item")
        board.clearContents()
        try require(board.writeObjects([limited, another]), "could not prepare limited snapshot")
        let beforeLimit = board.changeCount
        try require(DictationDeliveryService.capture(board, maximumBytes: 6) != nil, "exact limit must fit")
        try require(DictationDeliveryService.capture(board, maximumBytes: 5) == nil, "combined limit must reject")
        try require(board.changeCount == beforeLimit, "rejected snapshot changed clipboard")
        print("PASS native clipboard snapshot enforces a cumulative byte budget without writing")

        let ordinary = NSPasteboardItem()
        try require(ordinary.setData(Data([1, 2, 3]), forType: binaryType), "could not prepare ordinary item")
        let promised = NSPasteboardItem()
        let promiseType = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")
        try require(promised.setData(Data([1]), forType: promiseType), "could not prepare promise marker")
        board.clearContents()
        try require(board.writeObjects([ordinary, promised]), "could not prepare promise snapshot")
        let beforePromise = board.changeCount
        try require(DictationDeliveryService.capture(board) == nil, "promise must not be captured")
        try require(board.changeCount == beforePromise, "promise rejection changed clipboard")
        print("PASS native clipboard rejects file promises without writing")

        let composed = "/tmp/\u{e9}.txt"
        let decomposed = "/tmp/e\u{301}.txt"
        try require(composed == decomposed, "fixture must be canonically equivalent")
        try require(!composed.utf8.elementsEqual(decomposed.utf8), "fixture must differ in bytes")
        board.clearContents()
        try require(board.setString(composed, forType: .string), "could not prepare exact text")
        let exactCount = board.changeCount
        try require(
            DictationDeliveryService.ownsText(composed, on: board, changeCount: exactCount),
            "exact readback should succeed"
        )
        try require(
            !DictationDeliveryService.ownsText(decomposed, on: board, changeCount: exactCount),
            "canonically equivalent but byte-distinct readback must fail"
        )
        board.clearContents()
        try require(board.setString(composed, forType: .string), "could not replace exact text")
        try require(
            !DictationDeliveryService.ownsText(composed, on: board, changeCount: exactCount),
            "stale pasteboard generation must fail even with identical bytes"
        )
        print("PASS native clipboard readback requires exact UTF-8 and current change count")
    }
}
