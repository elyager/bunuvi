import AppKit
import XCTest
@testable import Bunuvi

final class TextInserterTests: XCTestCase {
    private func makePrivatePasteboard() -> NSPasteboard {
        let pb = NSPasteboard(name: .init("TextInserterTests.\(UUID().uuidString)"))
        addTeardownBlock { pb.releaseGlobally() }
        return pb
    }

    func testCopyAndRestorePreservesMultipleTypesAndRespectsChangeCountGuard() {
        let pb = makePrivatePasteboard()
        let originalItem = NSPasteboardItem()
        let customType = NSPasteboard.PasteboardType("dev.elyager.bunuvi.test-custom")
        originalItem.setString("original text", forType: .string)
        originalItem.setData(Data([0xDE, 0xAD, 0xBE, 0xEF]), forType: customType)
        pb.clearContents()
        pb.writeObjects([originalItem])

        // Snapshot original items, then simulate Bunuvi placing dictated text on the pasteboard.
        let saved = TextInserter.copyItems(from: pb)
        pb.clearContents()
        pb.setString("dictated text", forType: .string)
        let dictatedChangeCount = pb.changeCount

        // Restore succeeds when changeCount still matches the dictated paste.
        TextInserter.restore(items: saved, to: pb, ifChangeCount: dictatedChangeCount)
        XCTAssertEqual(pb.string(forType: .string), "original text")
        XCTAssertEqual(pb.data(forType: customType), Data([0xDE, 0xAD, 0xBE, 0xEF]))

        // If the user copies something newer before restore runs, restore must NOT clobber it.
        let staleChangeCount = pb.changeCount
        pb.clearContents()
        pb.setString("user copied something else", forType: .string)
        TextInserter.restore(items: saved, to: pb, ifChangeCount: staleChangeCount)
        XCTAssertEqual(pb.string(forType: .string), "user copied something else")
    }

    func testRestoreEmptySnapshotClearsPasteboardWhenUnmodified() {
        let pb = makePrivatePasteboard()
        pb.clearContents()
        let emptySaved = TextInserter.copyItems(from: pb)
        XCTAssertTrue(emptySaved.isEmpty)

        pb.setString("temporary paste", forType: .string)
        let count = pb.changeCount
        TextInserter.restore(items: emptySaved, to: pb, ifChangeCount: count)
        XCTAssertNil(pb.string(forType: .string))
    }

    @MainActor
    func testPasteLiveClearedOnCancelAfterPostToPreventSecretLeak() async throws {
        let pb = makePrivatePasteboard()
        pb.clearContents()
        pb.setString("copied-password-secret", forType: .string)

        var focused = true
        var pasteCount = 0
        let delivered = await TextInserter.pasteLive(
            "dictated text",
            pasteboard: pb,
            restoreDelay: 0.08,
            postPaste: {
                pasteCount += 1
                // Focus drops immediately after ⌘V is queued in the HID event stream.
                focused = false
            },
            stillFocused: { focused },
            delivered: { false }
        )

        XCTAssertFalse(delivered)
        XCTAssertEqual(pasteCount, 1)
        // Must NOT immediately restore the secret while the queued ⌘V is still in flight.
        XCTAssertNil(pb.string(forType: .string))

        // After the drain delay, the original clipboard is safely restored.
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(pb.string(forType: .string), "copied-password-secret")
    }

    @MainActor
    func testPasteLiveSkipsPostWhenCancelledBeforePosting() async {
        let pb = makePrivatePasteboard()
        pb.clearContents()
        pb.setString("copied-password-secret", forType: .string)

        var pasteCount = 0
        let delivered = await TextInserter.pasteLive(
            "dictated text",
            pasteboard: pb,
            restoreDelay: 0.05,
            postPaste: { pasteCount += 1 },
            stillFocused: { false },
            delivered: { false }
        )

        XCTAssertFalse(delivered)
        XCTAssertEqual(pasteCount, 0)
        XCTAssertEqual(pb.string(forType: .string), "copied-password-secret")
    }

    func testContainsConcealedDataDetectsPasswordManagerMarkers() {
        let pb = makePrivatePasteboard()
        pb.clearContents()
        pb.setString("normal text", forType: .string)
        XCTAssertFalse(TextInserter.containsConcealedData(pb))

        let secretItem = NSPasteboardItem()
        secretItem.setString("s3cr3t", forType: .string)
        secretItem.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        pb.clearContents()
        pb.writeObjects([secretItem])
        XCTAssertTrue(TextInserter.containsConcealedData(pb))
    }
}
