import Foundation

/// Virtual document backing an on-screen keyboard (`UITextInput`) for a remote
/// desktop session.
///
/// Remote desktop views have no real local text storage, yet iOS input methods
/// (Zhuyin, Pinyin, Kana, Hangul) require `UITextInput` marked-text ranges to
/// compose syllables and present candidates, and iOS's software Backspace key
/// relies on non-empty text before the caret to keep auto-repeating while held.
///
/// The buffer keeps a leading sentinel of spaces (never sent to the remote
/// computer), followed by a rolling window of recently committed text (for
/// contextual IME ranking and smart phrase revisions), followed by any active
/// marked composition (kept local until committed). Every mutation returns the
/// exact remote actions needed to keep the remote computer in sync.
public struct SoftwareTextInputBuffer: Equatable, Sendable {

    /// An action to forward to the remote computer.
    public enum Action: Equatable, Sendable {
        /// Tap Backspace on the remote computer `count` times.
        case deleteBackward(count: Int)
        /// Type committed text on the remote computer.
        case type(String)
    }

    public static let defaultSentinelLength = 64
    public static let minimumSentinelLength = 2
    public static let maximumCommittedUTF16 = 64

    /// Sentinel spaces at `0..<sentinelLength`, followed by recently committed
    /// text and any active marked text.
    private var storage: String
    /// Number of leading sentinel spaces in `storage`. Never sent remotely.
    private var sentinelLength: Int
    /// Current selection in UTF-16 code units.
    public private(set) var selectedRange: NSRange
    /// Active IME marked-text range in UTF-16 code units, or `nil`.
    public private(set) var markedRange: NSRange?

    public init() {
        self.sentinelLength = Self.defaultSentinelLength
        self.storage = String(repeating: " ", count: Self.defaultSentinelLength)
        self.selectedRange = NSRange(location: Self.defaultSentinelLength, length: 0)
        self.markedRange = nil
    }

    /// Total length of the virtual document in UTF-16 code units.
    public var utf16Length: Int {
        storage.utf16.count
    }

    /// Always true: the remote computer may have text before its caret even
    /// when nothing has been typed locally yet.
    public var hasText: Bool { true }

    /// The currently active uncommitted IME composition text, or `""`.
    public var markedText: String {
        guard let markedRange else { return "" }
        return substring(in: markedRange)
    }

    /// Returns the text in the given UTF-16 range, clamped to the document.
    public func text(in range: NSRange) -> String {
        substring(in: clamped(range))
    }

    /// Updates the selection in UTF-16 code units.
    ///
    /// When not composing, a collapsed caret is kept at or after the sentinel
    /// so iOS never believes the caret hit the beginning of the document and
    /// stops Backspace auto-repeat.
    public mutating func setSelectedRange(_ range: NSRange?) {
        guard let range else {
            selectedRange = NSRange(location: utf16Length, length: 0)
            return
        }
        var clampedRange = clamped(range)
        if markedRange == nil, clampedRange.length == 0, clampedRange.location < sentinelLength {
            clampedRange.location = sentinelLength
        }
        selectedRange = clampedRange
    }

    /// Sets or updates IME marked (uncommitted) text.
    ///
    /// Marked text is held locally until committed via ``unmarkText()``,
    /// ``insertText(_:isShortcut:)``, or ``replace(_:withText:)``.
    public mutating func setMarkedText(_ markedText: String?, selectedRange localSelection: NSRange) -> [Action] {
        let text = markedText ?? ""
        let textLength = text.utf16.count

        if let existingMarked = markedRange {
            let replaceStart = existingMarked.location
            storage = (storage as NSString).replacingCharacters(in: existingMarked, with: text)
            if textLength == 0 {
                markedRange = nil
                selectedRange = NSRange(location: replaceStart, length: 0)
            } else {
                markedRange = NSRange(location: replaceStart, length: textLength)
                selectedRange = resolvedMarkedSelection(localSelection, markedStart: replaceStart, markedLength: textLength)
            }
            return []
        }

        let currentSelection = clamped(selectedRange)
        let replaceStart = max(currentSelection.location, sentinelLength)
        let replaceEnd = max(NSMaxRange(currentSelection), replaceStart)

        var actions: [Action] = []
        if replaceEnd > replaceStart {
            let committedRange = NSRange(location: replaceStart, length: replaceEnd - replaceStart)
            actions = committedSuffixDiff(replacing: committedRange, with: "")
        }

        storage = (storage as NSString).replacingCharacters(
            in: NSRange(location: replaceStart, length: replaceEnd - replaceStart),
            with: text)
        if textLength == 0 {
            markedRange = nil
            selectedRange = NSRange(location: replaceStart, length: 0)
        } else {
            markedRange = NSRange(location: replaceStart, length: textLength)
            selectedRange = resolvedMarkedSelection(localSelection, markedStart: replaceStart, markedLength: textLength)
        }
        return actions
    }

    /// Commits the current marked text, sending it to the remote computer.
    public mutating func unmarkText() -> [Action] {
        guard let marked = markedRange else { return [] }
        let committedText = substring(in: marked)
        let afterMarked = substring(in: NSRange(location: NSMaxRange(marked), length: utf16Length - NSMaxRange(marked)))
        markedRange = nil
        selectedRange = NSRange(location: NSMaxRange(marked), length: 0)

        var actions: [Action] = []
        if !afterMarked.isEmpty {
            actions = diff(old: afterMarked, new: committedText + afterMarked)
        } else if !committedText.isEmpty {
            actions = [.type(committedText)]
        }

        if committedText.contains("\n") || committedText.contains("\r") {
            _ = reset()
        } else {
            trimCommittedIfNeeded()
        }
        return actions
    }

    /// Inserts committed text, replacing any active marked text or selection.
    ///
    /// Pass `isShortcut: true` when modifier keys are latched from the
    /// accessory bar so the shortcut letter is sent without polluting local
    /// text context.
    public mutating func insertText(_ text: String, isShortcut: Bool = false) -> [Action] {
        if isShortcut {
            _ = reset()
            return text.isEmpty ? [] : [.type(text)]
        }

        if let marked = markedRange {
            let afterMarked = substring(in: NSRange(location: NSMaxRange(marked), length: utf16Length - NSMaxRange(marked)))
            storage = (storage as NSString).replacingCharacters(in: marked, with: text)
            markedRange = nil
            selectedRange = NSRange(location: marked.location + text.utf16.count, length: 0)

            let actions: [Action]
            if !afterMarked.isEmpty {
                actions = diff(old: afterMarked, new: text + afterMarked)
            } else {
                actions = text.isEmpty ? [] : [.type(text)]
            }

            if text.contains("\n") || text.contains("\r") {
                _ = reset()
            } else {
                trimCommittedIfNeeded()
            }
            return actions
        }

        guard !text.isEmpty else { return [] }

        let currentSelection = clamped(selectedRange)
        let effectiveStart = max(currentSelection.location, sentinelLength)
        let effectiveEnd = max(NSMaxRange(currentSelection), effectiveStart)
        let actions = committedSuffixDiff(
            replacing: NSRange(location: effectiveStart, length: effectiveEnd - effectiveStart),
            with: text)

        storage = (storage as NSString).replacingCharacters(
            in: NSRange(location: effectiveStart, length: effectiveEnd - effectiveStart),
            with: text)
        selectedRange = NSRange(location: effectiveStart + text.utf16.count, length: 0)

        if text.contains("\n") || text.contains("\r") {
            _ = reset()
        } else {
            trimCommittedIfNeeded()
        }
        return actions
    }

    /// Handles Backspace from the on-screen keyboard.
    ///
    /// While marked text is active, deletes within the local composition and
    /// emits no remote events. Otherwise deletes committed text or consumes
    /// sentinel space so continuous hold-to-delete keeps firing indefinitely.
    public mutating func deleteBackward() -> [Action] {
        if let marked = markedRange {
            return deleteWithinMarkedText(marked)
        }

        let currentSelection = clamped(selectedRange)
        if currentSelection.length > 0 {
            let effectiveStart = max(currentSelection.location, sentinelLength)
            let effectiveEnd = max(NSMaxRange(currentSelection), effectiveStart)
            if effectiveEnd > effectiveStart {
                let actions = committedSuffixDiff(
                    replacing: NSRange(location: effectiveStart, length: effectiveEnd - effectiveStart),
                    with: "")
                storage = (storage as NSString).replacingCharacters(
                    in: NSRange(location: effectiveStart, length: effectiveEnd - effectiveStart),
                    with: "")
                selectedRange = NSRange(location: effectiveStart, length: 0)
                return actions
            }
            // Selection was entirely inside the sentinel.
            return consumeSentinelBackward()
        }

        if currentSelection.location > sentinelLength {
            let ns = storage as NSString
            let composed = ns.rangeOfComposedCharacterSequence(at: currentSelection.location - 1)
            let charStart = max(composed.location, sentinelLength)
            let deleteRange = NSRange(location: charStart, length: currentSelection.location - charStart)
            let actions = committedSuffixDiff(replacing: deleteRange, with: "")
            storage = ns.replacingCharacters(in: deleteRange, with: "")
            selectedRange = NSRange(location: charStart, length: 0)
            return actions
        }

        return consumeSentinelBackward()
    }

    /// Replaces an arbitrary UTF-16 range with `text` (used by iOS for CJK
    /// phrase revisions, double-space punctuation, dictation, and accelerated
    /// word-delete).
    public mutating func replace(_ range: NSRange, withText text: String) -> [Action] {
        let target = clamped(range)

        if let marked = markedRange {
            // Strictly inside marked text: keep composing locally.
            if target.location >= marked.location,
               NSMaxRange(target) <= NSMaxRange(marked),
               target != marked {
                storage = (storage as NSString).replacingCharacters(in: target, with: text)
                let newMarkedLength = marked.length - target.length + text.utf16.count
                if newMarkedLength <= 0 {
                    markedRange = nil
                } else {
                    markedRange = NSRange(location: marked.location, length: newMarkedLength)
                }
                selectedRange = NSRange(location: target.location + text.utf16.count, length: 0)
                return []
            }

            // Replaces the whole marked range or overlaps committed text + marked.
            let replaceStart = max(min(target.location, marked.location), sentinelLength)
            let replaceEnd = max(NSMaxRange(target), NSMaxRange(marked))

            let committedBeforeMarked = marked.location > replaceStart
                ? substring(in: NSRange(location: replaceStart, length: marked.location - replaceStart))
                : ""
            let committedAfterMarked = utf16Length > NSMaxRange(marked)
                ? substring(in: NSRange(location: NSMaxRange(marked), length: utf16Length - NSMaxRange(marked)))
                : ""
            let untouchedTail = utf16Length > replaceEnd
                ? substring(in: NSRange(location: replaceEnd, length: utf16Length - replaceEnd))
                : ""

            let oldRemoteTail = committedBeforeMarked + committedAfterMarked
            let newRemoteTail = text + untouchedTail
            let actions = diff(old: oldRemoteTail, new: newRemoteTail)

            storage = (storage as NSString).replacingCharacters(
                in: NSRange(location: replaceStart, length: replaceEnd - replaceStart),
                with: text)
            markedRange = nil
            selectedRange = NSRange(location: replaceStart + text.utf16.count, length: 0)

            if text.contains("\n") || text.contains("\r") {
                _ = reset()
            } else {
                trimCommittedIfNeeded()
            }
            return actions
        }

        let effectiveStart = max(target.location, sentinelLength)
        let effectiveEnd = max(NSMaxRange(target), effectiveStart)

        if effectiveStart == effectiveEnd {
            // Range was entirely within the sentinel prefix.
            if text.isEmpty {
                guard target.length > 0 else { return [] }
                return consumeSentinelBackward()
            }
            let actions = committedSuffixDiff(
                replacing: NSRange(location: sentinelLength, length: 0),
                with: text)
            storage = (storage as NSString).replacingCharacters(
                in: NSRange(location: sentinelLength, length: 0),
                with: text)
            selectedRange = NSRange(location: sentinelLength + text.utf16.count, length: 0)
            if text.contains("\n") || text.contains("\r") {
                _ = reset()
            } else {
                trimCommittedIfNeeded()
            }
            return actions
        }

        let committedRange = NSRange(location: effectiveStart, length: effectiveEnd - effectiveStart)
        let actions = committedSuffixDiff(replacing: committedRange, with: text)
        storage = (storage as NSString).replacingCharacters(in: committedRange, with: text)
        selectedRange = NSRange(location: effectiveStart + text.utf16.count, length: 0)

        if text.contains("\n") || text.contains("\r") {
            _ = reset()
        } else {
            trimCommittedIfNeeded()
        }
        return actions
    }

    /// Resets the buffer back to a fresh sentinel with no marked or committed
    /// text. Returns `true` if any state changed.
    @discardableResult
    public mutating func reset() -> Bool {
        let defaultSelection = NSRange(location: Self.defaultSentinelLength, length: 0)
        let changed = markedRange != nil
            || sentinelLength != Self.defaultSentinelLength
            || utf16Length != Self.defaultSentinelLength
            || selectedRange != defaultSelection
        guard changed else { return false }
        sentinelLength = Self.defaultSentinelLength
        storage = String(repeating: " ", count: Self.defaultSentinelLength)
        markedRange = nil
        selectedRange = defaultSelection
        return true
    }

    // MARK: - Private helpers

    private mutating func deleteWithinMarkedText(_ marked: NSRange) -> [Action] {
        let currentSelection = clamped(selectedRange)
        let markedEnd = NSMaxRange(marked)

        if currentSelection.length > 0 {
            let delStart = max(currentSelection.location, marked.location)
            let delEnd = min(NSMaxRange(currentSelection), markedEnd)
            guard delEnd > delStart else { return [] }
            storage = (storage as NSString).replacingCharacters(
                in: NSRange(location: delStart, length: delEnd - delStart),
                with: "")
            let remaining = marked.length - (delEnd - delStart)
            markedRange = remaining > 0 ? NSRange(location: marked.location, length: remaining) : nil
            selectedRange = NSRange(location: delStart, length: 0)
            return []
        }

        let caret = min(max(currentSelection.location, marked.location), markedEnd)
        guard caret > marked.location else { return [] }
        let ns = storage as NSString
        let composed = ns.rangeOfComposedCharacterSequence(at: caret - 1)
        let delStart = max(composed.location, marked.location)
        let delLength = caret - delStart
        storage = ns.replacingCharacters(in: NSRange(location: delStart, length: delLength), with: "")
        let remaining = marked.length - delLength
        markedRange = remaining > 0 ? NSRange(location: marked.location, length: remaining) : nil
        selectedRange = NSRange(location: delStart, length: 0)
        return []
    }

    /// Shrinks the sentinel by one space so the caret visibly moves backward
    /// for UIKit's repeat-delete loop, replenishing back to full length before
    /// the caret can ever reach offset 0.
    private mutating func consumeSentinelBackward() -> [Action] {
        if sentinelLength > Self.minimumSentinelLength {
            sentinelLength -= 1
            storage.removeFirst()
            selectedRange = NSRange(location: sentinelLength, length: 0)
        } else {
            let added = Self.defaultSentinelLength - sentinelLength
            storage = String(repeating: " ", count: added) + storage
            sentinelLength = Self.defaultSentinelLength
            selectedRange = NSRange(location: sentinelLength, length: 0)
        }
        return [.deleteBackward(count: 1)]
    }

    private mutating func trimCommittedIfNeeded() {
        guard markedRange == nil,
              selectedRange.length == 0,
              selectedRange.location == utf16Length else { return }

        let committedLength = utf16Length - sentinelLength
        guard committedLength > Self.maximumCommittedUTF16 else { return }

        let ns = storage as NSString
        var cut = utf16Length - Self.maximumCommittedUTF16
        if cut < utf16Length {
            let composed = ns.rangeOfComposedCharacterSequence(at: cut)
            if composed.location < cut {
                cut = NSMaxRange(composed)
            }
        }
        guard cut > sentinelLength else { return }
        let dropRange = NSRange(location: sentinelLength, length: cut - sentinelLength)
        storage = ns.replacingCharacters(in: dropRange, with: "")
        selectedRange = NSRange(location: utf16Length, length: 0)
    }

    private func resolvedMarkedSelection(
        _ localSelection: NSRange,
        markedStart: Int,
        markedLength: Int
    ) -> NSRange {
        let loc: Int
        if localSelection.location == NSNotFound {
            loc = markedLength
        } else {
            loc = max(0, min(localSelection.location, markedLength))
        }
        let len: Int
        if localSelection.length == NSNotFound || localSelection.length < 0 {
            len = 0
        } else {
            len = max(0, min(localSelection.length, markedLength - loc))
        }
        return NSRange(location: markedStart + loc, length: len)
    }

    private func committedSuffixDiff(replacing effectiveRange: NSRange, with replacement: String) -> [Action] {
        let tailStart = effectiveRange.location
        let oldTail = substring(in: NSRange(location: tailStart, length: utf16Length - tailStart))
        let afterRange = substring(in: NSRange(location: NSMaxRange(effectiveRange), length: utf16Length - NSMaxRange(effectiveRange)))
        return diff(old: oldTail, new: replacement + afterRange)
    }

    private func diff(old: String, new: String) -> [Action] {
        let oldChars = Array(old)
        let newChars = Array(new)
        var common = 0
        while common < oldChars.count, common < newChars.count, oldChars[common] == newChars[common] {
            common += 1
        }
        let deleteCount = oldChars.count - common
        let added = String(newChars[common...])

        var actions: [Action] = []
        if deleteCount > 0 {
            actions.append(.deleteBackward(count: deleteCount))
        }
        if !added.isEmpty {
            actions.append(.type(added))
        }
        return actions
    }

    private func clamped(_ range: NSRange) -> NSRange {
        let total = utf16Length
        guard range.location != NSNotFound else {
            return NSRange(location: total, length: 0)
        }
        let start = max(0, min(range.location, total))
        let rawLength = range.length == NSNotFound ? 0 : max(0, range.length)
        let end = min(start + rawLength, total)
        return NSRange(location: start, length: end - start)
    }

    private func substring(in range: NSRange) -> String {
        guard range.length > 0 else { return "" }
        return (storage as NSString).substring(with: range)
    }
}
