#if os(iOS)
import OpenScreensCore
import QuartzCore
import RFBProtocol
import SwiftUI
import UIKit
import rootshellVNC

/// The remote screen, drawn and driven with UIKit.
public struct RemoteCanvas: UIViewRepresentable {
    private let session: RemoteSession

    public init(session: RemoteSession) {
        self.session = session
    }

    public func makeUIView(context: Context) -> RemoteCanvasView {
        RemoteCanvasView(session: session)
    }

    public func updateUIView(_ view: RemoteCanvasView, context: Context) {}
}

/// Hosts the engine's picture layers and turns touches, Apple Pencil, mouse,
/// trackpad and keyboard input into remote input.
///
/// The view is split across three files: this one owns the picture, layout
/// and the locally drawn pointer; `TouchInput+iOS` owns gestures; and
/// `KeyboardInput+iOS` owns hardware and on-screen keyboards.
public final class RemoteCanvasView: UIView {
    let session: RemoteSession

    /// Holds everything that is part of the picture, and keeps it to the
    /// part of the screen the picture has: a picture zoomed in, or slid up
    /// from under a keyboard, would otherwise run on under the status bar.
    private let pictureLayer = CALayer()
    /// The Standard-mode framebuffer, which the engine draws on a layer of
    /// its own, as it does High Performance video. Both are hosted here.
    private var framebufferLayer: CALayer { session.engine.framebufferPresenter.layer }
    /// The pointer, drawn locally so it moves without waiting for the network.
    private let cursorLayer = CALayer()
    private var isTracking = false

    // MARK: Pointer state (shared with the touch extension)

    /// Where the remote pointer is, in remote pixels.
    var pointerLocation = CGPoint.zero
    var hasPlacedPointer = false
    var buttons: PointerButtons = []
    /// Whether a mouse, trackpad or Pencil is currently hovering. The system
    /// pointer is hidden over the picture and ours is drawn instead.
    var isHoveringWithPointer = false

    var touchState = TouchState()
    /// Whether the pinch under way came from a trackpad, without fingers on
    /// the glass.
    var trackpadPinchUnderWay = false
    var momentumLink: CADisplayLink?
    var momentum: ScrollMomentum?
    var momentumTimestamp: CFTimeInterval = 0
    var edgePanLink: CADisplayLink?
    var lastDragViewPoint: CGPoint?

    // MARK: Keyboard state (shared with the keyboard extension)

    /// What the hardware keyboard has down on the remote computer.
    var hardwareKeys = HardwareKeyPresses()
    lazy var textInput = RemoteTextInputController(session: session, owner: self)
    var showsSoftwareKeyboard = false
    let emptyInputView = UIView(frame: .zero)
    var keyboardAccessory: UIView?
    // UIKit reports the end frame in screen coordinates. Convert it again
    // when the canvas moves or is resized rather than keeping stale bounds.
    private var keyboardEndFrame: CGRect?
    private var floatingKeyboardFrame = CGRect.null

    /// Whether a drag of files from another app is over the picture.
    var isReceivingFileDrag = false

    /// Tells the SwiftUI layer when the on-screen keyboard is shown or hidden.
    var onKeyboardVisibilityChange: ((Bool) -> Void)?

    private var innerDisplayLayout = InnerDisplayLayout()

    /// Keeps two layouts of the screen from replacing each other without
    /// end. See ``publish(_:)``.
    private var layoutGuard = FlipFlopGuard<SessionChromeLayout>()

    /// Keeps the display refreshing as fast as it can while the picture
    /// moves. See ``VideoRefreshPacer``.
    private lazy var videoRefresh = VideoRefreshPacer { [weak self] in
        self?.session.engine.videoBandRenderer.frameCommitCount ?? 0
    }

    public init(session: RemoteSession) {
        self.session = session
        super.init(frame: .zero)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        clipsToBounds = true

        pictureLayer.masksToBounds = true
        pictureLayer.actions = ["bounds": NSNull(), "position": NSNull()]
        layer.addSublayer(pictureLayer)
        pictureLayer.addSublayer(session.engine.framebufferPresenter.layer)
        pictureLayer.addSublayer(session.engine.videoBandRenderer.containerLayer)
        pictureLayer.addSublayer(session.engine.secondaryVideoBandRenderer.containerLayer)

        cursorLayer.actions = [
            "contents": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull(),
        ]
        cursorLayer.zPosition = 10
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.35
        cursorLayer.shadowRadius = 1.5
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        pictureLayer.addSublayer(cursorLayer)

        installGestures()
        addInteraction(UIDropInteraction(delegate: self))
        installHingeObserver()
        observeKeyboardFrame()
        session.canvasBridge.attach(self)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Lifecycle

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if !isTracking {
                isTracking = true
                track(.layout)
                track(.cursor)
                track(.focus)
            }
        } else {
            isTracking = false
            videoRefresh.setActive(false)
            keyboardEndFrame = nil
            floatingKeyboardFrame = .null
            if session.canvasBridge.canvas === self {
                session.canvasBridge.keyboardInset = 0
            }
            releaseAllInput()
            stopMomentum()
            stopEdgePan()
        }
    }

    private enum Tracked: Sendable {
        case layout, cursor, focus
    }

    /// Re-runs one of the update passes whenever something it read changes.
    private func track(_ subject: Tracked) {
        guard isTracking else { return }
        withObservationTracking {
            switch subject {
            case .layout: applyLayout()
            case .cursor: applyCursor()
            case .focus: applyFocus()
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.track(subject)
            }
        }
    }

    /// Takes keyboard focus as soon as the session is live, so a hardware
    /// keyboard types into the remote computer without a tap first.
    private func applyFocus() {
        _ = session.focusRequests
        guard session.isConnected, window != nil, !isFirstResponder else { return }
        becomeFirstResponder()
    }

    // MARK: - Layout

    private var displayScale: CGFloat {
        window?.screen.scale ?? traitCollection.displayScale
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        updateViewportGeometry()
        applyLayout()
    }

    public override func safeAreaInsetsDidChange() {
        super.safeAreaInsetsDidChange()
        setNeedsLayout()
    }

    /// Pushes the view's size and the space to keep clear into the viewport.
    func updateViewportGeometry() {
        let previousVisibleRect = session.viewport.visibleRect
        let floatingFrameChanged = updateKeyboardObstruction()
        let scale = displayScale
        if session.viewport.viewSize != bounds.size {
            session.viewport.viewSize = bounds.size
        }
        if session.viewport.backingScale != scale {
            session.viewport.backingScale = scale
        }
        let measured = innerDisplayLayout.resolve(
            layout: chromeLayout(), size: bounds.size,
            posture: isOnExternalDisplay ? nil : session.canvasBridge.hingePosture)
        publish(measured)
        // What was given out, which while two layouts are undoing each
        // other is not the one just worked out.
        let layout = session.canvasBridge.chromeLayout ?? measured
        var insets = layout.pictureInsets
        if session.canvasBridge.deckIsLaptop {
            // Set down like a laptop, the half under the fold is the
            // keyboard's and never the picture's: the desktop is made for
            // the half above it and all of it is shown there.
            insets.bottom = max(insets.bottom, session.canvasBridge.deckInset)
            // And it goes all the way up. With only half the screen left, a
            // strip kept clear of the sensor housing is too much to give
            // away, and the housing over the middle of the menu bar is where
            // a MacBook has its notch.
            insets.top = 0
        }
        // The desktop is sized for the screen with nothing covering it. A
        // keyboard or trackpad deck neither resizes the remote desktop,
        // which would be slow and would rearrange the user's windows, nor
        // shrinks the picture, which would make it too small to read: the
        // picture slides up as far as it takes to show where the pointer is.
        let uncovered = CGSize(
            width: max(1, bounds.width - insets.left - insets.right),
            height: max(1, bounds.height - insets.top - insets.bottom))
        if session.viewport.insets != insets {
            session.viewport.insets = insets
        }
        let cover = max(0, session.canvasBridge.bottomObstruction - insets.bottom)
        if session.viewport.bottomCover != cover {
            session.viewport.bottomCover = cover
            if cover > 0, hasPlacedPointer {
                session.viewport.reveal(pointerLocation, margin: 36)
            }
        }
        if hasPlacedPointer, floatingFrameChanged || session.viewport.visibleRect != previousVisibleRect {
            revealPointerFromFloatingKeyboard()
        }
        session.viewDidResize(to: uncovered, displayScale: scale)
    }

    /// Gives the interface around the canvas a new layout of the screen,
    /// unless it would be one of two that keep replacing each other.
    ///
    /// The layout is worked out from what the system reports about the
    /// screen, and is meant never to change any of that. Should it do so
    /// on some device after all, this is what keeps the app answering.
    private func publish(_ layout: SessionChromeLayout) {
        let bridge = session.canvasBridge
        if layoutGuard.admits(layout, replacing: bridge.chromeLayout, at: CACurrentMediaTime()) {
            bridge.chromeLayout = layout
        }
    }

    /// Where the picture and the controls go on this screen as it is now.
    private func chromeLayout() -> SessionChromeLayout {
        // Only what the screen is, never what is showing on it. Asking the
        // status bar manager for the bar's frame from here made it apply a
        // pending change of the bar there and then, in the middle of this
        // layout, and lay the whole window out again.
        let orientation = window?.windowScene?.effectiveGeometry.interfaceOrientation
        let sensorSide: SessionChromeLayout.Side? = switch orientation {
        // Named for where the home indicator is; the sensors are opposite.
        case .landscapeRight: .left
        case .landscapeLeft: .right
        default: nil
        }
        let isCover = !isOnExternalDisplay && session.canvasBridge.hingePosture == .folded
        let occlusions: [CGRect]
        if #available(iOS 27.1, *), isCover, bounds.width > bounds.height {
            occlusions = reservedRegions(kind: .occlusion).map(\.frame)
        } else {
            occlusions = []
        }
        let corners = edgeInsets(for: .safeArea(cornerAdaptation: .vertical))
        return SessionChromeLayout(
            size: bounds.size,
            safeArea: Viewport.Insets(
                top: safeAreaInsets.top,
                left: safeAreaInsets.left,
                bottom: safeAreaInsets.bottom,
                right: safeAreaInsets.right),
            cornerTop: corners.top,
            cornerBottom: corners.bottom,
            sensorSide: sensorSide,
            isUprightCover: orientation == .portrait && isCover,
            coverOcclusions: occlusions)
    }

    private func applyLayout() {
        let engine = session.engine
        _ = session.canvasBridge.bottomObstruction
        let arrangement = session.arrangement
        let pictureSize = arrangement.size
        let isANewPicture = session.viewport.contentSize != pictureSize
        if isANewPicture {
            session.viewport.contentSize = pictureSize
        }
        if pictureSize.width > 0 {
            if !hasPlacedPointer {
                pointerLocation = CGPoint(x: pictureSize.width / 2, y: pictureSize.height / 2)
                hasPlacedPointer = true
            } else {
                // The picture can change shape under the pointer, when the
                // desktop is resized or two displays are rearranged.
                pointerLocation = CGPoint(
                    x: min(max(0, pointerLocation.x), max(0, pictureSize.width - 1)),
                    y: min(max(0, pointerLocation.y), max(0, pictureSize.height - 1)))
            }
        }
        if isANewPicture, hasPlacedPointer {
            if session.viewport.bottomCover > 0 {
                // A picture of another size starts from its top when the
                // keyboard or trackpad deck covers the bottom of the view.
                session.viewport.pan(by: CGSize(width: 0, height: bounds.height * 100))
                revealPointer()
            } else if !floatingKeyboardFrame.isNull {
                revealPointer()
            }
        }
        let content = session.viewport.contentRect
        let area = session.viewport.usableRect
        let isVideo = engine.isHighPerformanceMode
        let frames = arrangement.frames
        let scale = displayScale

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The same coordinates inside as outside: everything in the picture
        // is placed in the view's own terms, and only cut to the area.
        pictureLayer.bounds = area
        pictureLayer.position = CGPoint(x: area.midX, y: area.midY)
        framebufferLayer.isHidden = isVideo
        framebufferLayer.contentsScale = scale
        framebufferLayer.frame = content

        videoRefresh.setActive(isVideo && window != nil)
        let primary = engine.videoBandRenderer
        let secondary = engine.secondaryVideoBandRenderer
        primary.presentationScreen = window?.windowScene?.screen
        secondary.presentationScreen = primary.presentationScreen
        primary.containerLayer.isHidden = !isVideo
        secondary.containerLayer.isHidden = !isVideo || frames.count < 2
        if isVideo, pictureSize.width > 0, pictureSize.height > 0 {
            primary.setPixelScale(scale)
            secondary.setPixelScale(scale)
            let unit = content.width / pictureSize.width
            func place(_ frame: CGRect) -> CGRect {
                CGRect(
                    x: content.minX + frame.minX * unit,
                    y: content.minY + frame.minY * unit,
                    width: frame.width * unit,
                    height: frame.height * unit)
            }
            if frames.count >= 2 {
                primary.setViewBounds(place(frames[0]))
                secondary.setViewBounds(place(frames[1]))
            } else {
                primary.setViewBounds(content)
            }
        }
        CATransaction.commit()
        positionCursor()
    }

    // MARK: - Pointer drawing

    private var cursorHotspot = CGPoint.zero

    /// Whether the pointer should be drawn here rather than by the remote
    /// computer or by nobody.
    private var drawsCursor: Bool {
        guard session.isConnected, !session.settings.observeOnly,
              session.engine.activeCursorRendering == .client,
              session.engine.remoteCursorPresence != .hidden else { return false }
        // On a display of its own nothing touches the picture, and the
        // pointer is the only way to see where the trackpad has put it.
        if isOnExternalDisplay { return true }
        // In touch mode the finger is the pointer; drawing one as well only
        // helps when something is hovering or a relative mode is in use.
        return session.settings.touchInput == .trackpad
            || isHoveringWithPointer
            || session.canvasBridge.isDeckVisible
    }

    private var isOnExternalDisplay: Bool {
        window?.windowScene?.session.role == .windowExternalDisplayNonInteractive
    }

    private func applyCursor() {
        let engine = session.engine
        _ = session.viewport.scale
        _ = session.settings.touchInput
        _ = session.canvasBridge.isDeckVisible
        guard drawsCursor else {
            cursorLayer.isHidden = true
            return
        }
        let image: CGImage
        let hotspot: CGPoint
        if let cursor = engine.remoteCursor {
            image = cursor.image
            hotspot = CGPoint(x: cursor.hotspotX, y: cursor.hotspotY)
        } else {
            image = Self.fallbackArrow
            hotspot = CGPoint(x: 4, y: 3)
        }
        // Draw the pointer at its size on the remote screen, but keep it big
        // enough to follow when the desktop is scaled down to a phone.
        let natural = CGFloat(image.height) * session.viewport.scale
        let height = min(max(natural, 20), 72)
        let factor = height / CGFloat(max(1, image.height))
        cursorHotspot = CGPoint(x: hotspot.x * factor, y: hotspot.y * factor)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.contents = image
        cursorLayer.contentsScale = displayScale
        cursorLayer.bounds = CGRect(x: 0, y: 0, width: CGFloat(image.width) * factor, height: height)
        cursorLayer.anchorPoint = .zero
        cursorLayer.isHidden = false
        CATransaction.commit()
        positionCursor()
    }

    func positionCursor() {
        guard !cursorLayer.isHidden else { return }
        let point = session.viewport.viewPoint(for: pointerLocation)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cursorLayer.position = CGPoint(x: point.x - cursorHotspot.x, y: point.y - cursorHotspot.y)
        CATransaction.commit()
    }

    func refreshCursorVisibility() {
        applyCursor()
    }

    /// A plain arrow used until the remote computer has described its pointer.
    private static let fallbackArrow: CGImage = {
        let size = CGSize(width: 28, height: 40)
        let renderer = UIGraphicsImageRenderer(size: size)
        let image = renderer.image { context in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 4, y: 3))
            path.addLine(to: CGPoint(x: 4, y: 31))
            path.addLine(to: CGPoint(x: 11, y: 25))
            path.addLine(to: CGPoint(x: 16, y: 36))
            path.addLine(to: CGPoint(x: 20.5, y: 34))
            path.addLine(to: CGPoint(x: 15.5, y: 23.5))
            path.addLine(to: CGPoint(x: 24, y: 23.5))
            path.close()
            context.cgContext.setLineJoin(.round)
            UIColor.white.setStroke()
            path.lineWidth = 3
            path.stroke()
            UIColor.black.setFill()
            path.fill()
        }
        return image.cgImage!
    }()

    // MARK: - Keyboard frame

    /// Avoid the floating keyboard rather than panning towards an inset
    /// that would immediately put the pointer under it again.
    @discardableResult
    func revealPointer() -> Bool {
        guard !floatingKeyboardFrame.isNull else {
            return session.viewport.reveal(pointerLocation, margin: 36)
        }
        let viewport = session.viewport
        if !viewport.visibleRect.contains(viewport.viewPoint(for: pointerLocation)) {
            session.viewport.reveal(pointerLocation, margin: 36)
        }
        revealPointerFromFloatingKeyboard()
        return session.viewport.offset != viewport.offset
    }

    private func revealPointerFromFloatingKeyboard() {
        session.viewport.reveal(pointerLocation, from: floatingKeyboardFrame, margin: 12)
    }

    /// Tracks how much of the view the on-screen keyboard covers, so the
    /// picture can move out from under it.
    private func observeKeyboardFrame() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardFrameWillChange(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillHide(_:)),
            name: UIResponder.keyboardWillHideNotification,
            object: nil)
    }

    @objc private func keyboardFrameWillChange(_ notification: Notification) {
        guard let window, isFirstResponder,
              let frame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        if let screen = notification.object as? UIScreen, screen !== window.screen { return }
        setKeyboardEndFrame(frame, notification: notification)
    }

    @objc private func keyboardWillHide(_ notification: Notification) {
        if let screen = notification.object as? UIScreen, screen !== window?.screen { return }
        setKeyboardEndFrame(nil, notification: notification)
    }

    private func setKeyboardEndFrame(_ frame: CGRect?, notification: Notification) {
        guard keyboardEndFrame != frame else { return }
        keyboardEndFrame = frame
        let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double ?? 0.25
        UIView.animate(withDuration: duration) {
            self.updateViewportGeometry()
            self.layoutIfNeeded()
        }
    }

    private func updateKeyboardObstruction() -> Bool {
        let localFrame: CGRect?
        if let window, let keyboardEndFrame {
            localFrame = convert(keyboardEndFrame, from: window.screen.coordinateSpace)
        } else {
            localFrame = nil
        }
        let obstruction = KeyboardObstruction(frame: localFrame, in: bounds)
        if session.canvasBridge.keyboardInset != obstruction.bottomInset {
            session.canvasBridge.keyboardInset = obstruction.bottomInset
        }

        let floating = obstruction.floatingFrame
        guard floating != floatingKeyboardFrame else { return false }
        floatingKeyboardFrame = floating
        return true
    }

    // MARK: - Foldables

    /// How a foldable is held decides what the lower part of the screen is
    /// for, and moves the picture out of the way of it.
    private func installHingeObserver() {
        guard #available(iOS 27.1, *) else { return }
        let interaction = UIHingeInteraction { [weak self] _, update in
            // How the phone is folded says nothing about a desktop drawn on
            // a display of its own.
            guard let self, !self.isOnExternalDisplay else { return }
            let bridge = self.session.canvasBridge
            let hinge = update.hinge
            let isClosed = hinge?.status == .closed
            let isHalfOpen = hinge.map {
                HingePosture.isLaptopLike(
                    isPartiallyOpen: $0.status == .partiallyOpen, angle: $0.angle,
                    wasLaptopLike: bridge.hingeIsPartiallyOpen)
            } ?? false
            // The first report says how the device is held, even when that
            // is open; no report, or none any more, says nothing.
            let posture = hinge.map { _ in
                DevicePosture.resolve(hingeIsClosed: isClosed, hingeIsLaptopLike: isHalfOpen)
            }
            let postureChanged = bridge.hingePosture != posture
            bridge.hingePosture = posture
            self.session.devicePostureChanged(to: posture)
            // A hinge reports every small movement of a device held in the
            // hand. Only a change of posture is anything to act on.
            guard postureChanged || bridge.hingeIsPartiallyOpen != isHalfOpen
                || bridge.hingeIsClosed != isClosed else { return }
            bridge.hingeIsPartiallyOpen = isHalfOpen
            bridge.hingeIsClosed = isClosed
            self.setNeedsLayout()
        }
        addInteraction(interaction)
    }
}

/// Asks a ProMotion display to refresh at its fastest while the remote
/// picture is moving, and lets it slow down again when the picture stands
/// still.
///
/// High Performance pictures go to the screen through a sample-buffer layer,
/// which tells the system nothing about how often they come. Left to itself
/// the display may refresh at 60 Hz or less, where a Mac's 50 or 60 pictures
/// a second land unevenly. At 120 Hz each lands within 8 ms of its time.
final class VideoRefreshPacer: NSObject {
    private let commits: () -> UInt64
    private var link: CADisplayLink?
    private var lastCount: UInt64 = 0
    private var stillTicks = 0
    private var isFast = false

    /// Refreshes without a new picture before the display may slow down:
    /// half a second at 120 Hz.
    private static let stillTicksBeforeSlowing = 60

    init(commits: @escaping () -> UInt64) {
        self.commits = commits
    }

    func setActive(_ active: Bool) {
        if active {
            guard link == nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            lastCount = commits()
            stillTicks = 0
            isFast = false
            apply(fast: true, to: link)
            link.add(to: .main, forMode: .common)
            self.link = link
        } else {
            link?.invalidate()
            link = nil
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        let count = commits()
        if count != lastCount {
            lastCount = count
            stillTicks = 0
            if !isFast { apply(fast: true, to: link) }
        } else {
            stillTicks += 1
            if isFast, stillTicks > Self.stillTicksBeforeSlowing {
                apply(fast: false, to: link)
            }
        }
    }

    private func apply(fast: Bool, to link: CADisplayLink) {
        isFast = fast
        link.preferredFrameRateRange = fast
            ? CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
            // Still looked at ten times a second, to notice the next picture.
            : CAFrameRateRange(minimum: 10, maximum: 30, preferred: 10)
    }

    isolated deinit {
        link?.invalidate()
    }
}

/// The channel between a session's SwiftUI chrome and its UIKit canvas.
///
/// The toolbar needs to ask the canvas to show the keyboard, and the canvas
/// needs to know how much of itself the chrome is covering. Both sides talk
/// to this object instead of to each other.
@Observable
public final class CanvasBridge {
    /// Height at the bottom of the canvas covered by the on-screen keyboard.
    public internal(set) var keyboardInset: CGFloat = 0
    /// Height at the bottom of the canvas covered by the trackpad deck.
    public var deckInset: CGFloat = 0
    /// Height at the bottom of the canvas that the picture should stay above.
    public var bottomObstruction: CGFloat { max(keyboardInset, deckInset) }
    /// Whether the deck has the lower half of the screen to itself, as the
    /// keyboard and trackpad of a laptop. The desktop is then made for the
    /// half above it, the way a laptop's screen is all above its keyboard,
    /// rather than for the whole screen with the deck over the bottom of it.
    public var deckIsLaptop = false
    /// Whether the on-screen keyboard is up.
    public internal(set) var isKeyboardVisible = false
    /// Uncommitted IME composition text from the on-screen keyboard (e.g. Zhuyin, Pinyin).
    public internal(set) var markedText: String = ""
    /// Whether a hardware keyboard is attached.
    public internal(set) var hasHardwareKeyboard = false
    /// Whether a foldable device is being held half open like a laptop,
    /// with one half of the screen flat and the other standing.
    public internal(set) var hingeIsPartiallyOpen = false
    /// Whether a foldable device is shut, with the session on the screen
    /// outside.
    public internal(set) var hingeIsClosed = false
    /// How the phone is held, as its hinge last said, or nil where it has
    /// said nothing. A session on a display of its own is not told, and
    /// is told again from this when the desktop comes back to the phone.
    public internal(set) var hingePosture: DevicePosture?
    /// Where the picture and the controls go on the screen the canvas is
    /// on. Nil until the canvas has been laid out.
    public internal(set) var chromeLayout: SessionChromeLayout?
    /// Counts touches on the remote screen, so that controls that are out
    /// only while they are wanted know when to go.
    public internal(set) var canvasTouches = 0
    /// Whether the trackpad deck is showing under the picture.
    public var isDeckVisible = false

    @ObservationIgnored weak var canvas: RemoteCanvasView?
    @ObservationIgnored weak var activeTextInput: RemoteTextInputController?

    public init() {}

    func attach(_ canvas: RemoteCanvasView) {
        self.canvas = canvas
    }

    func resetTextInput() {
        activeTextInput?.reset()
        if activeTextInput !== canvas?.textInput {
            canvas?.textInput.reset()
        }
    }

    func clearMarkedText() {
        (activeTextInput ?? canvas?.textInput)?.clearMarkedText()
    }

    func commitMarkedText() {
        (activeTextInput ?? canvas?.textInput)?.commitMarkedText()
    }

    public func showKeyboard() {
        canvas?.setSoftwareKeyboardVisible(true)
    }

    public func hideKeyboard() {
        canvas?.setSoftwareKeyboardVisible(false)
    }

    public func toggleKeyboard() {
        canvas?.setSoftwareKeyboardVisible(!isKeyboardVisible)
    }

    /// Moves the pointer by a finger movement made on the trackpad deck.
    public func deckMoved(by delta: CGSize, interval: TimeInterval) {
        canvas?.movePointerRelatively(by: delta, interval: interval)
    }

    /// Says that the remote screen is being worked on from somewhere other
    /// than the canvas: the trackpad deck moves its pointer too.
    public func noteWorkOnRemoteScreen() {
        canvasTouches &+= 1
    }

    public func deckClicked(_ button: PointerButtons = .left) {
        noteWorkOnRemoteScreen()
        canvas?.clickAtPointer(button)
    }

    public func deckScrolled(
        by delta: CGSize, phase: AppleScrollEvent.Phase, releaseVelocity: CGSize = .zero
    ) {
        canvas?.scrollAtPointer(by: delta, phase: phase, releaseVelocity: releaseVelocity)
    }

    public func deckDrag(began: Bool) {
        canvas?.setDragAtPointer(began)
    }

    /// A scroll from a trackpad surface, in the surface's own phases.
    public func deckScrolled(by delta: CGSize, phase: TrackpadPhase, releaseVelocity: CGSize) {
        let scrollPhase: AppleScrollEvent.Phase = switch phase {
        case .began: .began
        case .changed: .changed
        case .ended: .ended
        case .cancelled: .cancelled
        }
        canvas?.scrollAtPointer(by: delta, phase: scrollPhase, releaseVelocity: releaseVelocity)
    }

    /// Two fingers pinching on a trackpad surface: a Mac's pinch to zoom.
    public func deckMagnified(by delta: CGFloat, phase: TrackpadPhase) {
        canvas?.magnifyAtPointer(by: delta, phase: phase)
    }

    /// Two fingers turning on a trackpad surface.
    public func deckRotated(by degrees: CGFloat, phase: TrackpadPhase) {
        canvas?.rotateAtPointer(by: degrees, phase: phase)
    }

    /// Three fingers tapped on a trackpad surface.
    public func deckLookUp() {
        canvas?.lookUpAtPointer()
    }

    /// Three or four fingers swiping on a trackpad surface.
    public func deckSwiped(fingers: Int, translation: CGSize, phase: TrackpadPhase, axis: TrackpadSwipeAxis) {
        noteWorkOnRemoteScreen()
        canvas?.swipeOnMac(fingers: fingers, translation: translation, phase: phase, axis: axis)
    }
}
#endif
