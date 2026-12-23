#if os(iOS)
import GameController
import OpenScreensCore
import SwiftUI
import UIKit

// Keyboard input on iPhone and iPad.
//
// The canvas is always the first responder while a session is live. A
// hardware keyboard reaches it through the press events below; the on-screen
// keyboard reaches it through `UITextInput` (which enables CJK IME composition
// such as Zhuyin/Pinyin and continuous hold-to-delete repeat). Whether the
// on-screen keyboard is visible is controlled by swapping the input view: an
// empty view keeps focus (so hardware keys keep working) without showing any
// keys.

final class TextBufferPosition: UITextPosition {
    let offset: Int

    init(offset: Int) {
        self.offset = offset
        super.init()
    }
}

final class TextBufferRange: UITextRange {
    let range: NSRange

    init(range: NSRange) {
        self.range = range
        super.init()
    }

    override var start: UITextPosition { TextBufferPosition(offset: range.location) }
    override var end: UITextPosition { TextBufferPosition(offset: range.location + range.length) }
    override var isEmpty: Bool { range.length == 0 }
}

/// Shared `UITextInput` backing for both the remote canvas and the external-
/// display typing trackpad.
final class RemoteTextInputController {
    private let session: RemoteSession
    private weak var owner: (UIView & UITextInput)?
    private var buffer = SoftwareTextInputBuffer()

    var markedTextStyle: [NSAttributedString.Key: Any]?
    weak var inputDelegate: (any UITextInputDelegate)?
    let tokenizer: any UITextInputTokenizer

    init(session: RemoteSession, owner: UIView & UITextInput) {
        self.session = session
        self.owner = owner
        self.tokenizer = UITextInputStringTokenizer(textInput: owner)
    }

    var hasText: Bool { buffer.hasText }

    var beginningOfDocument: UITextPosition {
        TextBufferPosition(offset: 0)
    }

    var endOfDocument: UITextPosition {
        TextBufferPosition(offset: buffer.utf16Length)
    }

    var selectedTextRange: UITextRange? {
        get { TextBufferRange(range: buffer.selectedRange) }
        set {
            let range = (newValue as? TextBufferRange)?.range
            buffer.setSelectedRange(range)
        }
    }

    var markedTextRange: UITextRange? {
        buffer.markedRange.map(TextBufferRange.init)
    }

    func text(in range: UITextRange) -> String? {
        guard let range = range as? TextBufferRange else { return nil }
        return buffer.text(in: range.range)
    }

    func replace(_ range: UITextRange, withText text: String) {
        session.canvasBridge.activeTextInput = self
        guard session.canSendInput, let range = range as? TextBufferRange else { return }
        let actions = buffer.replace(range.range, withText: text)
        syncMarkedText()
        perform(actions)
    }

    func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        session.canvasBridge.activeTextInput = self
        guard session.canSendInput else { return }
        let actions = buffer.setMarkedText(markedText, selectedRange: selectedRange)
        syncMarkedText()
        perform(actions)
    }

    func unmarkText() {
        session.canvasBridge.activeTextInput = self
        guard session.canSendInput else {
            _ = buffer.reset()
            syncMarkedText()
            return
        }
        let actions = buffer.unmarkText()
        syncMarkedText()
        perform(actions)
    }

    func insertText(_ text: String) {
        session.canvasBridge.activeTextInput = self
        guard session.canSendInput else { return }
        // Modifiers latched from the key bar wrap the next character, which
        // is what turns "c" into ⌘C.
        let actions = buffer.insertText(text, isShortcut: !session.latchedModifiers.isEmpty)
        syncMarkedText()
        perform(actions)
    }

    func deleteBackward() {
        session.canvasBridge.activeTextInput = self
        guard session.canSendInput else { return }
        let actions = buffer.deleteBackward()
        syncMarkedText()
        perform(actions)
    }

    func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        guard let from = fromPosition as? TextBufferPosition,
              let to = toPosition as? TextBufferPosition else { return nil }
        let total = buffer.utf16Length
        let a = max(0, min(from.offset, total))
        let b = max(0, min(to.offset, total))
        let lo = min(a, b)
        let hi = max(a, b)
        return TextBufferRange(range: NSRange(location: lo, length: hi - lo))
    }

    func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        guard let pos = position as? TextBufferPosition else { return nil }
        let target = pos.offset + offset
        guard target >= 0, target <= buffer.utf16Length else { return nil }
        return TextBufferPosition(offset: target)
    }

    func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
        let delta: Int = switch direction {
        case .left, .up: -offset
        case .right, .down: offset
        @unknown default: offset
        }
        return self.position(from: position, offset: delta)
    }

    func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        guard let a = position as? TextBufferPosition,
              let b = other as? TextBufferPosition else { return .orderedSame }
        if a.offset < b.offset { return .orderedAscending }
        if a.offset > b.offset { return .orderedDescending }
        return .orderedSame
    }

    func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        guard let a = from as? TextBufferPosition,
              let b = toPosition as? TextBufferPosition else { return 0 }
        return b.offset - a.offset
    }

    func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        guard let range = range as? TextBufferRange else { return nil }
        return switch direction {
        case .left, .up: range.start
        case .right, .down: range.end
        @unknown default: range.end
        }
    }

    func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
        guard let pos = position as? TextBufferPosition else { return nil }
        let total = buffer.utf16Length
        let clamped = max(0, min(pos.offset, total))
        return switch direction {
        case .left, .up: TextBufferRange(range: NSRange(location: 0, length: clamped))
        case .right, .down: TextBufferRange(range: NSRange(location: clamped, length: total - clamped))
        @unknown default: TextBufferRange(range: NSRange(location: clamped, length: total - clamped))
        }
    }

    func firstRect(for range: UITextRange) -> CGRect {
        caretRect()
    }

    func caretRect() -> CGRect {
        let height = owner?.bounds.height ?? 0
        return CGRect(x: 16, y: max(0, height - 80), width: 2, height: 22)
    }

    /// Resets local marked and committed text context when focus or remote
    /// cursor state changes outside of `UITextInput` callbacks.
    func reset() {
        var preview = buffer
        guard preview.reset() else {
            syncMarkedText()
            return
        }
        guard let owner else {
            _ = buffer.reset()
            syncMarkedText()
            return
        }
        inputDelegate?.textWillChange(owner)
        inputDelegate?.selectionWillChange(owner)
        _ = buffer.reset()
        syncMarkedText()
        inputDelegate?.selectionDidChange(owner)
        inputDelegate?.textDidChange(owner)
    }

    func clearMarkedText() {
        guard !buffer.markedText.isEmpty else { return }
        reset()
    }

    func commitMarkedText() {
        guard !buffer.markedText.isEmpty else { return }
        guard let owner else {
            let actions = buffer.unmarkText()
            syncMarkedText()
            perform(actions)
            return
        }
        inputDelegate?.textWillChange(owner)
        inputDelegate?.selectionWillChange(owner)
        let actions = buffer.unmarkText()
        syncMarkedText()
        inputDelegate?.selectionDidChange(owner)
        inputDelegate?.textDidChange(owner)
        perform(actions)
    }

    private func perform(_ actions: [SoftwareTextInputBuffer.Action]) {
        guard session.canSendInput else { return }
        for action in actions {
            switch action {
            case .deleteBackward(let count):
                for _ in 0..<count {
                    session.tap(.special(.delete))
                }
            case .type(let text):
                session.type(text)
            }
        }
    }

    private func syncMarkedText() {
        let current = buffer.markedText
        if session.canvasBridge.markedText != current {
            session.canvasBridge.markedText = current
        }
    }
}

extension RemoteCanvasView: UITextInput {

    public override var canBecomeFirstResponder: Bool { true }

    public override var inputView: UIView? {
        showsSoftwareKeyboard ? nil : emptyInputView
    }

    public override var inputAccessoryView: UIView? {
        showsSoftwareKeyboard ? keyboardAccessory : nil
    }

    @discardableResult
    public override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            session.canvasBridge.activeTextInput = textInput
        }
        return accepted
    }

    @discardableResult
    public override func resignFirstResponder() -> Bool {
        textInput.reset()
        return super.resignFirstResponder()
    }

    func claimFocus() {
        if !isFirstResponder {
            becomeFirstResponder()
        }
    }

    func setSoftwareKeyboardVisible(_ visible: Bool) {
        guard visible != showsSoftwareKeyboard else { return }
        showsSoftwareKeyboard = visible
        if visible, keyboardAccessory == nil {
            keyboardAccessory = makeKeyboardAccessory()
        }
        if !visible {
            textInput.reset()
        }
        claimFocus()
        reloadInputViews()
        session.canvasBridge.isKeyboardVisible = visible
        onKeyboardVisibilityChange?(visible)
    }

    private func makeKeyboardAccessory() -> UIView {
        let host = UIHostingController(rootView: KeyboardAccessoryBar(session: session, bridge: session.canvasBridge))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        let container = UIInputView(
            frame: CGRect(x: 0, y: 0, width: 320, height: KeyboardAccessoryBar.height),
            inputViewStyle: .keyboard)
        container.allowsSelfSizing = true
        container.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: container.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            host.view.heightAnchor.constraint(equalToConstant: KeyboardAccessoryBar.height),
        ])
        return container
    }

    // MARK: On-screen keyboard (UITextInput + UIKeyInput)

    public var hasText: Bool { textInput.hasText }

    public func insertText(_ text: String) {
        textInput.insertText(text)
    }

    public func deleteBackward() {
        textInput.deleteBackward()
    }

    public var selectedTextRange: UITextRange? {
        get { textInput.selectedTextRange }
        set { textInput.selectedTextRange = newValue }
    }

    public var markedTextRange: UITextRange? {
        textInput.markedTextRange
    }

    public var markedTextStyle: [NSAttributedString.Key: Any]? {
        get { textInput.markedTextStyle }
        set { textInput.markedTextStyle = newValue }
    }

    public var beginningOfDocument: UITextPosition {
        textInput.beginningOfDocument
    }

    public var endOfDocument: UITextPosition {
        textInput.endOfDocument
    }

    public var inputDelegate: (any UITextInputDelegate)? {
        get { textInput.inputDelegate }
        set { textInput.inputDelegate = newValue }
    }

    public var tokenizer: any UITextInputTokenizer {
        textInput.tokenizer
    }

    public func text(in range: UITextRange) -> String? {
        textInput.text(in: range)
    }

    public func replace(_ range: UITextRange, withText text: String) {
        textInput.replace(range, withText: text)
    }

    public func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        textInput.setMarkedText(markedText, selectedRange: selectedRange)
    }

    public func unmarkText() {
        textInput.unmarkText()
    }

    public func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
        textInput.textRange(from: fromPosition, to: toPosition)
    }

    public func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
        textInput.position(from: position, offset: offset)
    }

    public func position(
        from position: UITextPosition,
        in direction: UITextLayoutDirection,
        offset: Int
    ) -> UITextPosition? {
        textInput.position(from: position, in: direction, offset: offset)
    }

    public func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
        textInput.compare(position, to: other)
    }

    public func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
        textInput.offset(from: from, to: toPosition)
    }

    public func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
        textInput.position(within: range, farthestIn: direction)
    }

    public func characterRange(
        byExtending position: UITextPosition,
        in direction: UITextLayoutDirection
    ) -> UITextRange? {
        textInput.characterRange(byExtending: position, in: direction)
    }

    public func baseWritingDirection(
        for position: UITextPosition,
        in direction: UITextStorageDirection
    ) -> NSWritingDirection {
        .natural
    }

    public func setBaseWritingDirection(_ writingDirection: NSWritingDirection, for range: UITextRange) {}

    public func firstRect(for range: UITextRange) -> CGRect {
        textInput.firstRect(for: range)
    }

    public func caretRect(for position: UITextPosition) -> CGRect {
        textInput.caretRect()
    }

    public func selectionRects(for range: UITextRange) -> [UITextSelectionRect] {
        []
    }

    public func closestPosition(to point: CGPoint) -> UITextPosition? {
        textInput.endOfDocument
    }

    public func closestPosition(to point: CGPoint, within range: UITextRange) -> UITextPosition? {
        range.end
    }

    public func characterRange(at point: CGPoint) -> UITextRange? {
        nil
    }

    // Remote text fields have their own ideas about correction and
    // capitalisation; the local keyboard should not second-guess them.
    public var autocorrectionType: UITextAutocorrectionType {
        get { .no }
        set {}
    }

    public var autocapitalizationType: UITextAutocapitalizationType {
        get { .none }
        set {}
    }

    public var spellCheckingType: UITextSpellCheckingType {
        get { .no }
        set {}
    }

    public var smartQuotesType: UITextSmartQuotesType {
        get { .no }
        set {}
    }

    public var smartDashesType: UITextSmartDashesType {
        get { .no }
        set {}
    }

    public var smartInsertDeleteType: UITextSmartInsertDeleteType {
        get { .no }
        set {}
    }

    public var keyboardAppearance: UIKeyboardAppearance {
        get { .dark }
        set {}
    }

    // MARK: Hardware keyboard

    public override var keyCommands: [UIKeyCommand]? {
        HardwareKeyPresses.keyCommands(for: session, action: #selector(sendToRemote(_:)))
    }

    @objc private func sendToRemote(_ command: UIKeyCommand) {
        textInput.reset()
        hardwareKeys.tapped(command, for: session)
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = hardwareKeys.began(presses, for: session)
        if unhandled.count < presses.count {
            textInput.reset()
        }
        if !unhandled.isEmpty {
            super.pressesBegan(unhandled, with: event)
        }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = hardwareKeys.ended(presses, for: session)
        if !unhandled.isEmpty {
            super.pressesEnded(unhandled, with: event)
        }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = hardwareKeys.ended(presses, for: session)
        if !unhandled.isEmpty {
            super.pressesCancelled(unhandled, with: event)
        }
    }

    func releaseAllKeys() {
        textInput.reset()
        hardwareKeys.releaseAll(for: session)
    }
}

/// What the presses of a hardware keyboard send to the remote computer, for
/// whichever view has them: the canvas, or the trackpad that stands in for
/// it on the phone while the desktop is on a display.
struct HardwareKeyPresses {
    /// Hardware keys that are down and were sent to the remote computer.
    private var pressedKeys: Set<UIKeyboardHIDUsage> = []
    /// What those of them that are modifiers were sent as.
    private var pressedModifiers: [UIKeyboardHIDUsage: ModifierKey] = [:]

    // MARK: Shortcuts of the app's menus

    /// The shortcuts of the menus every app is given: Find, Spelling, the
    /// sidebar, a new window. UIKit takes them before a view hears of the
    /// key, unless the view asks for them by name.
    ///
    /// Found by typing every letter and mark with every set of modifiers on
    /// iPadOS 27.2. ⌘Q, ⌘H, ⌘M, ⌥⌘D, ⌃⌘Q, ⌘Tab, ⌘Space and the screenshots
    /// never arrive, asked for or not; `CommandStandIn` is for those.
    private static let menuShortcuts: [(input: String, modifiers: UIKeyModifierFlags)] = [
        ("f", .command), ("f", [.command, .alternate]), ("g", .command), ("g", [.command, .shift]),
        ("e", .command), (";", .command), (";", [.command, .shift]), (":", .command), (":", [.command, .shift]),
        ("s", [.command, .control]), ("n", .command), ("w", .command),
    ]

    /// Asks for the shortcuts of the app's menus on behalf of a view, while
    /// they are to go to the remote computer.
    static func keyCommands(for session: RemoteSession, action: Selector) -> [UIKeyCommand]? {
        guard session.canSendInput, session.settings.captureSystemShortcuts else { return nil }
        return menuShortcuts.map { shortcut in
            let command = UIKeyCommand(input: shortcut.input, modifierFlags: shortcut.modifiers, action: action)
            command.wantsPriorityOverSystemBehavior = true
            command.allowsAutomaticLocalization = false
            command.allowsAutomaticMirroring = false
            return command
        }
    }

    /// One of them was typed. Its modifiers are held, and were sent as any
    /// others; of the key itself this is all there is to hear.
    mutating func tapped(_ command: UIKeyCommand, for session: RemoteSession) {
        guard session.canSendInput, let text = command.input, let scalar = text.unicodeScalars.first else { return }
        // Which character it is and not which key was pressed, which nobody
        // says. A keyboard layout that has these elsewhere is a rare one.
        let key = KeyCodes.macKey(forKeysym: Keysym.scalar(scalar))
        let stroke = KeyStroke(
            key: -1, macKeyCode: key?.code, text: text, textWithoutOption: text, shortcutText: text)
        session.hardwareKeyDown(stroke)
        session.hardwareKeyUp(key: stroke.key)
    }

    // MARK: Presses

    /// Sends the presses that are for the remote computer, and returns the
    /// rest, for the responder chain.
    mutating func began(_ presses: Set<UIPress>, for session: RemoteSession) -> Set<UIPress> {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard session.canSendInput, let key = press.key else {
                unhandled.insert(press)
                continue
            }
            let usage = key.keyCode
            if let modifier = ModifierKey(hidUsage: usage.rawValue).map(session.settings.commandStandIn.meaning) {
                pressedKeys.insert(usage)
                pressedModifiers[usage] = modifier
                session.hardwareModifier(modifier, down: true)
            } else if usage == .keyboardCapsLock {
                // Reported as a press; the flags say which state it left
                // Caps Lock in.
                session.hardwareCapsLock(isOn: key.modifierFlags.contains(.alphaShift))
            } else if let stroke = Self.stroke(for: key) {
                pressedKeys.insert(usage)
                session.hardwareKeyDown(stroke)
            } else {
                unhandled.insert(press)
            }
        }
        return unhandled
    }

    /// Lets go of the keys that were sent, and returns the presses that
    /// were not.
    mutating func ended(_ presses: Set<UIPress>, for session: RemoteSession) -> Set<UIPress> {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let usage = press.key?.keyCode, pressedKeys.remove(usage) != nil else {
                unhandled.insert(press)
                continue
            }
            if let modifier = pressedModifiers.removeValue(forKey: usage) {
                session.hardwareModifier(modifier, down: false)
            } else {
                session.hardwareKeyUp(key: usage.rawValue)
            }
        }
        return unhandled
    }

    mutating func releaseAll(for session: RemoteSession) {
        session.releaseHardwareKeys()
        pressedKeys.removeAll()
        pressedModifiers.removeAll()
    }

    /// Describes a key press by what it types on the keyboard's layout.
    private static func stroke(for key: UIKey) -> KeyStroke? {
        let usage = key.keyCode.rawValue
        let keyCode = KeyCodes.macKeyCode(forHIDUsage: usage)
        if let special = KeyCodes.keysym(forHIDUsage: usage) {
            return KeyStroke(key: usage, macKeyCode: keyCode, special: special)
        }
        let plain = typedText(key.charactersIgnoringModifiers)
        let composed = typedText(key.characters)
        guard !plain.isEmpty || !composed.isEmpty else { return nil }
        // With Control held the system reports a control code, and a dead
        // key reports nothing it types by itself; both fall back to the
        // key's own character.
        let isShortcut = !key.modifierFlags.intersection([.command, .control]).isEmpty
        return KeyStroke(
            key: usage,
            macKeyCode: keyCode,
            text: isShortcut || composed.isEmpty ? plain : composed,
            textWithoutOption: plain.isEmpty ? composed : plain,
            shortcutText: plain.lowercased())
    }

    /// The text a key reports, without the placeholders UIKit uses for keys
    /// that type nothing.
    private static func typedText(_ text: String) -> String {
        guard let first = text.unicodeScalars.first,
              first.value >= 0x20, first.value != 0x7F,
              !text.hasPrefix("UIKeyInput"), text != "Dead" else { return "" }
        return text
    }
}

// MARK: - Key bar above the on-screen keyboard

/// The row of keys the on-screen keyboard does not have: modifiers, Escape,
/// Tab and arrows.
struct KeyboardAccessoryBar: View {
    static let height: CGFloat = 52

    let session: RemoteSession
    let bridge: CanvasBridge
    /// Puts the keyboard away, for a keyboard that is not the canvas's.
    var onHide: (() -> Void)?

    var body: some View {
        if !bridge.markedText.isEmpty {
            HStack(spacing: 6) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 0) {
                            Text(bridge.markedText)
                                .font(.system(size: 18, weight: .medium))
                                .underline()
                                .foregroundStyle(Color.primary)
                            Rectangle()
                                .fill(Color.accentColor)
                                .frame(width: 2, height: 20)
                                .padding(.leading, 1)
                                .id("markedEnd")
                        }
                        .padding(.horizontal, 12)
                        .frame(minHeight: 38)
                    }
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(.quaternary)
                    }
                    .onChange(of: bridge.markedText) {
                        proxy.scrollTo("markedEnd", anchor: .trailing)
                    }
                }
                Button {
                    bridge.commitMarkedText()
                } label: {
                    AccessoryKeyLabel(symbol: "return")
                }
                .accessibilityLabel("Commit Composition")
                Button {
                    bridge.clearMarkedText()
                } label: {
                    AccessoryKeyLabel(symbol: "xmark")
                }
                .accessibilityLabel("Clear Composition")
            }
            .padding(.horizontal, 10)
            .frame(height: Self.height)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ModifierKeys(session: session)
                    Divider()
                        .frame(height: 24)
                        .padding(.horizontal, 2)
                    ForEach(Self.keys, id: \.self) { key in
                        RepeatingKeyButton(key: key, session: session)
                    }
                    Menu {
                        ForEach(1...12, id: \.self) { number in
                            Button("F\(number)") {
                                bridge.resetTextInput()
                                session.tap(.function(number))
                            }
                        }
                    } label: {
                        AccessoryKeyLabel(text: "F1–12")
                    }
                    Button {
                        if let onHide {
                            onHide()
                        } else {
                            bridge.hideKeyboard()
                        }
                    } label: {
                        AccessoryKeyLabel(symbol: "keyboard.chevron.compact.down")
                    }
                    .accessibilityLabel("Hide Keyboard")
                }
                .padding(.horizontal, 10)
                .frame(height: Self.height)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
    }

    private static let keys: [SpecialKey] = [
        .escape, .tab, .left, .down, .up, .right, .forwardDelete, .home, .end, .pageUp, .pageDown,
    ]
}

/// The four modifier keys. Tap to apply to the next key; double-tap to lock.
struct ModifierKeys: View {
    let session: RemoteSession

    var body: some View {
        ForEach(KeyModifiers.displayOrder, id: \.rawValue) { modifier in
            let isOn = session.latchedModifiers.contains(modifier)
            Button {
                session.toggleLatched(modifier)
            } label: {
                AccessoryKeyLabel(
                    text: modifier.symbols,
                    isHighlighted: isOn,
                    isLocked: isOn && session.modifiersAreLocked)
            }
            .simultaneousGesture(TapGesture(count: 2).onEnded {
                session.latchedModifiers.insert(modifier)
                session.modifiersAreLocked = true
            })
            .accessibilityLabel(modifier.title(of: modifier, on: session.computer.kind))
            .accessibilityAddTraits(isOn ? .isSelected : [])
            .sensoryFeedback(.selection, trigger: isOn)
        }
    }
}

/// A key that repeats while held, for arrows and delete.
struct RepeatingKeyButton: View {
    let key: SpecialKey
    let session: RemoteSession
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        AccessoryKeyLabel(text: key.glyph)
            .contentShape(.rect)
            .onLongPressGesture(minimumDuration: 0.35, maximumDistance: 30) {
                // Recognised: the key is being held. Repeat until released.
            } onPressingChanged: { isPressing in
                if isPressing {
                    session.canvasBridge.resetTextInput()
                    session.tap(.special(key))
                    guard key.repeatsWhenHeld else { return }
                    repeatTask = Task {
                        try? await Task.sleep(for: .milliseconds(400))
                        while !Task.isCancelled {
                            session.tap(.special(key))
                            try? await Task.sleep(for: .milliseconds(55))
                        }
                    }
                } else {
                    repeatTask?.cancel()
                    repeatTask = nil
                }
            }
            .accessibilityLabel(key.title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                session.canvasBridge.resetTextInput()
                session.tap(.special(key))
            }
    }
}

struct AccessoryKeyLabel: View {
    var text: String?
    var symbol: String?
    var isHighlighted = false
    var isLocked = false

    var body: some View {
        Group {
            if let symbol {
                Image(systemName: symbol)
            } else {
                Text(text ?? "")
            }
        }
        .font(.system(size: 17, weight: .medium, design: .rounded))
        .foregroundStyle(isHighlighted ? Color.white : Color.primary)
        .frame(minWidth: 40, minHeight: 38)
        .padding(.horizontal, 5)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isHighlighted ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary))
        }
        .overlay(alignment: .topTrailing) {
            if isLocked {
                Image(systemName: "lock.fill")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(4)
            }
        }
    }
}

/// Watches for hardware keyboards coming and going.
@Observable
final class HardwareKeyboardMonitor {
    private(set) var isAttached = GCKeyboard.coalesced != nil
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []

    init() {
        let center = NotificationCenter.default
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isAttached = GCKeyboard.coalesced != nil
                }
            })
        }
    }

    isolated deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
#endif
