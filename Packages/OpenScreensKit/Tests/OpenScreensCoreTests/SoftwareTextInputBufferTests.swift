import Foundation
import Testing
@testable import OpenScreensCore

@Suite("SoftwareTextInputBuffer")
struct SoftwareTextInputBufferTests {

    @Test func zhuyinCompositionHoldsMarkedTextLocallyUntilCommittedViaInsertText() {
        var buffer = SoftwareTextInputBuffer()
        let startOffset = SoftwareTextInputBuffer.defaultSentinelLength

        // Typing ㄓ -> ㄓㄨ -> ㄓㄨˋ emits nothing remotely.
        #expect(buffer.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0)).isEmpty)
        #expect(buffer.markedText == "ㄓ")
        #expect(buffer.markedRange == NSRange(location: startOffset, length: 1))
        #expect(buffer.selectedRange == NSRange(location: startOffset + 1, length: 0))

        #expect(buffer.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0)).isEmpty)
        #expect(buffer.markedText == "ㄓㄨ")

        #expect(buffer.setMarkedText("ㄓㄨˋ", selectedRange: NSRange(location: 3, length: 0)).isEmpty)
        #expect(buffer.markedText == "ㄓㄨˋ")
        #expect(buffer.text(in: NSRange(location: startOffset, length: 3)) == "ㄓㄨˋ")

        // Choosing candidate "注" via insertText replaces marked text and sends it once.
        let commitActions = buffer.insertText("注")
        #expect(commitActions == [.type("注")])
        #expect(buffer.markedRange == nil)
        #expect(buffer.markedText.isEmpty)
        #expect(buffer.selectedRange == NSRange(location: startOffset + 1, length: 0))
        #expect(buffer.text(in: NSRange(location: startOffset, length: 1)) == "注")
    }

    @Test func zhuyinCompositionCommitsOnceViaUnmarkText() {
        var buffer = SoftwareTextInputBuffer()

        #expect(buffer.setMarkedText("注音", selectedRange: NSRange(location: 2, length: 0)).isEmpty)
        #expect(buffer.unmarkText() == [.type("注音")])
        #expect(buffer.markedRange == nil)
        #expect(buffer.markedText.isEmpty)
        // Calling unmarkText again is a no-op and never duplicates text.
        #expect(buffer.unmarkText().isEmpty)
    }

    @Test func backspaceInsideMarkedTextEditsLocallyWithoutSendingRemoteBackspace() {
        var buffer = SoftwareTextInputBuffer()
        let startOffset = SoftwareTextInputBuffer.defaultSentinelLength

        #expect(buffer.setMarkedText("ㄓㄨ", selectedRange: NSRange(location: 2, length: 0)).isEmpty)
        #expect(buffer.deleteBackward().isEmpty)
        #expect(buffer.markedText == "ㄓ")
        #expect(buffer.markedRange == NSRange(location: startOffset, length: 1))

        #expect(buffer.deleteBackward().isEmpty)
        #expect(buffer.markedText.isEmpty)
        #expect(buffer.markedRange == nil)
        #expect(buffer.selectedRange == NSRange(location: startOffset, length: 0))

        // Next backspace has no marked text and forwards to the remote computer.
        #expect(buffer.deleteBackward() == [.deleteBackward(count: 1)])
    }

    @Test func holdingBackspaceRepeatsIndefinitelyWithoutReachingBeginningOfDocument() {
        var buffer = SoftwareTextInputBuffer()

        #expect(buffer.insertText("abc") == [.type("abc")])

        for _ in 0..<200 {
            #expect(buffer.hasText)
            #expect(buffer.selectedRange.location > 0)
            let before = buffer.selectedRange.location
            let actions = buffer.deleteBackward()
            #expect(actions == [.deleteBackward(count: 1)])
            #expect(buffer.selectedRange.location > 0)
            // Caret always moves on every delete (shrinks, then replenishes).
            #expect(buffer.selectedRange.location != before)
        }
    }

    @Test func acceleratedDeleteAcrossSentinelSendsSingleBackspace() {
        var buffer = SoftwareTextInputBuffer()
        let allSentinel = NSRange(location: 0, length: buffer.utf16Length)

        #expect(buffer.replace(allSentinel, withText: "") == [.deleteBackward(count: 1)])
        #expect(buffer.selectedRange.location >= SoftwareTextInputBuffer.minimumSentinelLength)
        #expect(buffer.hasText)
    }

    @Test func smartPhraseRevisionUsesMinimalDiff() {
        var buffer = SoftwareTextInputBuffer()
        let startOffset = SoftwareTextInputBuffer.defaultSentinelLength

        #expect(buffer.insertText("注因") == [.type("注因")])
        // iOS IME revises "注因" -> "注音": should keep "注", delete 1 char, type "音".
        let actions = buffer.replace(NSRange(location: startOffset, length: 2), withText: "注音")
        #expect(actions == [.deleteBackward(count: 1), .type("音")])
        #expect(buffer.text(in: NSRange(location: startOffset, length: 2)) == "注音")
    }

    @Test func replaceWholeMarkedRangeCommitsWithoutDuplicates() {
        var buffer = SoftwareTextInputBuffer()

        #expect(buffer.setMarkedText("ㄓㄨˋ", selectedRange: NSRange(location: 3, length: 0)).isEmpty)
        let marked = buffer.markedRange!
        #expect(buffer.replace(marked, withText: "注") == [.type("注")])
        #expect(buffer.markedRange == nil)
        #expect(buffer.unmarkText().isEmpty)
    }

    @Test func latchedShortcutDropsMarkedTextAndResetsContext() {
        var buffer = SoftwareTextInputBuffer()

        #expect(buffer.insertText("hello") == [.type("hello")])
        #expect(buffer.setMarkedText("ㄓ", selectedRange: NSRange(location: 1, length: 0)).isEmpty)
        #expect(buffer.insertText("c", isShortcut: true) == [.type("c")])
        #expect(buffer.markedRange == nil)
        #expect(buffer.utf16Length == SoftwareTextInputBuffer.defaultSentinelLength)
    }

    @Test func newlineCommitsAndResetsCommittedContext() {
        var buffer = SoftwareTextInputBuffer()

        #expect(buffer.insertText("測試") == [.type("測試")])
        #expect(buffer.insertText("\n") == [.type("\n")])
        #expect(buffer.utf16Length == SoftwareTextInputBuffer.defaultSentinelLength)
        #expect(buffer.selectedRange == NSRange(location: SoftwareTextInputBuffer.defaultSentinelLength, length: 0))
    }

    @Test func surrogatePairsDeleteAndTrimOnComposedBoundaries() {
        var buffer = SoftwareTextInputBuffer()
        let startOffset = SoftwareTextInputBuffer.defaultSentinelLength

        #expect(buffer.insertText("😀") == [.type("😀")])
        #expect(buffer.selectedRange == NSRange(location: startOffset + 2, length: 0))
        #expect(buffer.deleteBackward() == [.deleteBackward(count: 1)])
        #expect(buffer.selectedRange == NSRange(location: startOffset, length: 0))

        // Fill past maximumCommittedUTF16 with emoji (2 UTF-16 units each) and verify trimming stays valid.
        let many = String(repeating: "😀", count: 40)
        #expect(buffer.insertText(many) == [.type(many)])
        #expect(buffer.utf16Length - SoftwareTextInputBuffer.defaultSentinelLength <= SoftwareTextInputBuffer.maximumCommittedUTF16)
    }

    @Test func setSelectedRangeCannotParkCaretAtZeroWhenNotComposing() {
        var buffer = SoftwareTextInputBuffer()

        buffer.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(buffer.selectedRange.location == SoftwareTextInputBuffer.defaultSentinelLength)
    }
}
