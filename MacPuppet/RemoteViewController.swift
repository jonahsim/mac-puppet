import SwiftUI
import UIKit
import RoyalVNCKit

/// Full-screen remote desktop: a zoomable view of the Mac's screen plus
/// touch handling that turns gestures into mouse input.
///
/// Gestures in either input mode:
///   - pinch: zoom the view; two-finger drag: scroll on the Mac
///   - two-finger tap: right-click
/// `InputMode.trackpad`: one-finger drag moves the cursor, tap clicks at the
///   cursor, press-and-hold then drag = click-drag.
/// `InputMode.touch`: tap clicks where you tap, one-finger drag pans the zoomed
///   view, press-and-hold then drag = click-drag from that spot.
/// With the helper (Video and Trackpad), a three-finger swipe left or right
/// changes desktop, and a three-finger swipe up or down opens Mission Control or
/// App Exposé.
///
/// `InputMode.trackpad` is not the Trackpad connection mode (`trackpadOnly`),
/// which shows no picture, always uses that input mode and pinches on the Mac.
/// In Video, showing or hiding the keyboard picks the input mode; Rescue Mode
/// starts in the last one used.
final class RemoteViewController: UIViewController {
    /// How one finger drives the pointer.
    enum InputMode: String {
        case trackpad, touch
    }

    /// Exactly one of `vnc` and `video` is set.
    private let vnc: VNCSession?
    private let video: VideoSession?
    private let input: RemoteInput
    private let scrollView = UIScrollView()
    private let framebufferView = FramebufferView()
    private let keyInput: KeyInputView
    private var displayLink: CADisplayLink?

    private var framebufferSize: CGSize = .zero
    private var pointer: CGPoint = .zero
    private var isFitted = true
    private var lastDragLocation: CGPoint = .zero

    private var singlePan: UIPanGestureRecognizer!
    private var press: UILongPressGestureRecognizer!
    private var stickyFingers = 0
    private var fingerButtons: [Int: UIButton] = [:]
    private var macPinch: UIPinchGestureRecognizer!
    private var lastPinchScale: CGFloat = 1
    private var swipeDone = false
    private var modeButton: UIButton!
    /// Video only, and only while the Mac has more than one display.
    private var displayButton: UIButton?
    /// In the slider panel, Video only.
    private var soundButton: UIButton?
    private let hint = UILabel()
    /// The Mac's volume and brightness sliders beside the toolbar; Video and
    /// Trackpad only.
    private var sliderPanel: UIView?
    private var sliderFade: Task<Void, Never>?
    private let volumeSlider = UISlider()
    private let brightnessSlider = UISlider()
    private let noVolumeLabel = UILabel()
    private let noBrightnessLabel = UILabel()
    private let toolbar = UIStackView()
    private var toolbarFade: Task<Void, Never>?
    private var sideViewport: [NSLayoutConstraint] = []
    private var fullViewport: [NSLayoutConstraint] = []
    private var insetViewport: [NSLayoutConstraint] = []
    private var fullScreenVideo: Bool { video != nil && !noPicture && !keyInput.isFirstResponder }
    private let toolGroup = UIStackView()
    private let lockButton = UIButton(type: .system)
    private var inputLocked = false
    private var restoreKeyboard = false
    private let toolsButton = UIButton()
    private let keyboardButton = UIButton()
    private var showingTools = false
    private var bottomLayout: [NSLayoutConstraint] = []
    private var sideLayout: [NSLayoutConstraint] = []
    private var dictation: Dictation?
    private var micButton: UIButton?
    private let clipboardStatus = UILabel()
    private var statusFade: Task<Void, Never>?
    /// Control only: no picture, the user watches the Mac itself.
    private var trackpadOnly: Bool { video?.trackpadOnly ?? false }
    /// Trackpad mode, or Video with the display turned off.
    private var noPicture: Bool { trackpadOnly || video?.displayOff == true }
    private let haptics = UIImpactFeedbackGenerator(style: .light)

    private var mode: InputMode {
        didSet {
            UserDefaults.standard.set(mode.rawValue, forKey: "inputMode")
            applyMode()
        }
    }

    convenience init(session: VNCSession) {
        self.init(input: session, vnc: session, video: nil)
    }

    convenience init(video: VideoSession) {
        self.init(input: video, vnc: nil, video: video)
    }

    private init(input: RemoteInput, vnc: VNCSession?, video: VideoSession?) {
        self.input = input
        self.vnc = vnc
        self.video = video
        self.keyInput = KeyInputView(input: input)
        self.mode = InputMode(rawValue: UserDefaults.standard.string(forKey: "inputMode") ?? "") ?? .trackpad
        // Without a picture, tapping "where you see it" is meaningless. (Setting
        // this in init doesn't overwrite the saved preference.)
        if video?.trackpadOnly == true { mode = .trackpad }
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    // MARK: Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.delegate = self
        scrollView.backgroundColor = .black
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.panGestureRecognizer.maximumNumberOfTouches = 1
        view.addSubview(scrollView)
        scrollView.addSubview(framebufferView)

        view.addSubview(keyInput)

        installGestures()
        installToolbar()
        installHint()
        applyMode()
        keyInput.onVisibilityChange = { [weak self] in self?.keyboardDidShowOrHide() }

        if let vnc {
            vnc.display = self
            framebufferDidChange(vnc.framebuffer)
            if let cursor = vnc.cursor { cursorDidChange(cursor) }
        }
        if let video {
            // The Mac's cursor is part of the video, so none is drawn here.
            if !video.trackpadOnly {
                framebufferView.layer.addSublayer(video.displayLayer)
            }
            video.onScreen = { [weak self] size, cursor, displays in
                guard let self else { return }
                self.displayButton?.isHidden = displays < 2
                self.contentSizeDidChange(size, cursor: cursor)
            }
            if let screen = video.screen { video.onScreen?(screen.size, screen.cursor, screen.displays) }
            video.onClipboardStatus = { [weak self] in self?.showClipboardStatus($0) }
            video.onLevelsChange = { [weak self] in self?.showMacLevels() }
            showMacLevels()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if vnc != nil { startDisplayLink() }
        if !inputLocked { keyInput.becomeFirstResponder() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        dictation?.stop()
        toolbarFade?.cancel()
        displayLink?.invalidate()
        displayLink = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateZoomLimits()
    }

    // MARK: Rendering

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    fileprivate func renderIfNeeded() {
        guard let vnc, let framebuffer = vnc.framebuffer, vnc.consumeDirty() else { return }
        framebufferView.setImage(framebuffer.cgImage)
    }

    // MARK: Zooming

    private func updateZoomLimits() {
        let bounds = scrollView.bounds.size
        guard framebufferSize.width > 0, framebufferSize.height > 0,
              bounds.width > 0, bounds.height > 0 else { return }

        let fit = min(bounds.width / framebufferSize.width, bounds.height / framebufferSize.height)
        scrollView.minimumZoomScale = fit
        scrollView.maximumZoomScale = noPicture ? fit : max(fit, 2)
        // Setting the limits can create the zoom recognizer, which would
        // compete with the Mac pinch.
        scrollView.pinchGestureRecognizer?.isEnabled = !noPicture
        if isFitted || scrollView.zoomScale < fit {
            scrollView.zoomScale = fit
        }
        centerContent()
    }

    private func centerContent() {
        let bounds = scrollView.bounds.size
        let content = scrollView.contentSize
        let insetX = max(0, (bounds.width - content.width) / 2)
        let insetY = max(0, (bounds.height - content.height) / 2)
        scrollView.contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
        framebufferView.updateCursorScale(forZoom: scrollView.zoomScale)
    }

    // MARK: Gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2

        press = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        press.minimumPressDuration = 0.35

        singlePan = UIPanGestureRecognizer(target: self, action: #selector(handleSinglePan(_:)))
        singlePan.minimumNumberOfTouches = 1
        singlePan.maximumNumberOfTouches = 1

        let scrollPan = UIPanGestureRecognizer(target: self, action: #selector(handleScrollPan(_:)))
        scrollPan.minimumNumberOfTouches = 2
        scrollPan.maximumNumberOfTouches = 2

        macPinch = UIPinchGestureRecognizer(target: self, action: #selector(handleMacPinch(_:)))
        macPinch.delegate = self
        macPinch.isEnabled = trackpadOnly

        let swipe = UIPanGestureRecognizer(target: self, action: #selector(handleSwipe(_:)))
        swipe.minimumNumberOfTouches = 3
        swipe.maximumNumberOfTouches = 3
        swipe.isEnabled = video != nil  // the Mac acts on these through the helper

        // Video only: hold two thumbs still to bring the keyboard back.
        if video != nil, !trackpadOnly {
            let reveal = UITapGestureRecognizer(target: self, action: #selector(revealToolbar))
            reveal.numberOfTouchesRequired = 3
            scrollView.addGestureRecognizer(reveal)

            let thumbs = UILongPressGestureRecognizer(target: self, action: #selector(handleThumbsHold(_:)))
            thumbs.numberOfTouchesRequired = 2
            thumbs.minimumPressDuration = 0.5
            // A quick two-finger tap is still a right-click, sent once the hold can't be.
            twoFingerTap.require(toFail: thumbs)
            scrollView.addGestureRecognizer(thumbs)
        }

        let recognizers: [UIGestureRecognizer] = [tap, twoFingerTap, press, singlePan, scrollPan,
                                                  macPinch, swipe]
        for recognizer in recognizers {
            scrollView.addGestureRecognizer(recognizer)
        }
    }

    private func applyMode() {
        guard isViewLoaded else { return }
        singlePan.isEnabled = mode == .trackpad || stickyFingers > 0
        press.isEnabled = stickyFingers == 0
        video?.isTrackpad = mode == .trackpad
        scrollView.panGestureRecognizer.isEnabled = mode == .touch && stickyFingers == 0
        let symbol = mode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.point.up.left"
        modeButton.configuration?.image = UIImage(systemName: symbol)
        modeButton.accessibilityLabel = mode == .trackpad ? "Switch to touch" : "Switch to trackpad"
    }

    @objc private func handleThumbsHold(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !keyInput.isFirstResponder else { return }
        haptics.impactOccurred()
        keyInput.becomeFirstResponder()
    }

    @objc private func handleMacPinch(_ gesture: UIPinchGestureRecognizer) {
        switch gesture.state {
        case .began:
            lastPinchScale = 1
            video?.mouseMove(x: 0, y: 0)  // settles where the pointer is
            video?.magnify(by: 0, phase: .began)
            fallthrough
        case .changed:
            video?.magnify(by: gesture.scale / lastPinchScale - 1, phase: .changed)
            lastPinchScale = gesture.scale
        case .ended, .cancelled, .failed:
            video?.magnify(by: 0, phase: .ended)
        default:
            break
        }
    }

    @objc private func handleSwipe(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            swipeDone = false
        case .changed, .ended:
            let moved = gesture.translation(in: view)
            guard !swipeDone, max(abs(moved.x), abs(moved.y)) > 50 else { return }
            swipeDone = true  // once per swipe
            let action: VideoProtocol.Action
            if abs(moved.x) > abs(moved.y) {
                // As on the Mac, the desktops follow the fingers.
                action = moved.x < 0 ? .spaceRight : .spaceLeft
            } else if abs(moved.y) > abs(moved.x) {
                action = moved.y < 0 ? .missionControl : .appExpose
            } else {
                return
            }
            video?.perform(action)
        default:
            break
        }
    }

    /// Location of a gesture in Mac screen pixels, clamped to the screen.
    private func macPoint(of gesture: UIGestureRecognizer) -> CGPoint {
        clamp(gesture.location(in: framebufferView))
    }

    private func clamp(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), max(framebufferSize.width - 1, 0)),
                y: min(max(point.y, 0), max(framebufferSize.height - 1, 0)))
    }

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        if fullScreenVideo, toolbar.alpha == 0,
           !framebufferView.bounds.contains(gesture.location(in: framebufferView)) {
            return revealToolbar()
        }
        if stickyFingers == 1 { return handleTwoFingerTap(gesture) }
        guard stickyFingers == 0 else { return }
        if mode == .touch { movePointer(to: macPoint(of: gesture)) }
        click(.left)
    }

    @objc private func handleTwoFingerTap(_ gesture: UITapGestureRecognizer) {
        if mode == .touch { movePointer(to: macPoint(of: gesture)) }
        haptics.impactOccurred()
        click(.right)
    }

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            if mode == .touch { movePointer(to: macPoint(of: gesture)) }
            lastDragLocation = gesture.location(in: view)
            haptics.impactOccurred()
            let (x, y) = wire(pointer)
            keyInput.forgetText()  // the click may move the Mac's caret
            input.mouseButtonDown(.left, x: x, y: y)
        case .changed:
            if mode == .touch {
                movePointer(to: macPoint(of: gesture))
            } else {
                let location = gesture.location(in: view)
                let delta = CGPoint(x: location.x - lastDragLocation.x, y: location.y - lastDragLocation.y)
                lastDragLocation = location
                movePointer(by: delta, velocity: .zero)
            }
        case .ended, .cancelled, .failed:
            let (x, y) = wire(pointer)
            input.mouseButtonUp(.left, x: x, y: y)
        default:
            break
        }
    }

    @objc private func handleSinglePan(_ gesture: UIPanGestureRecognizer) {
        if stickyFingers == 1 { return handleScrollPan(gesture) }
        if stickyFingers == 2 { return handleSwipe(gesture) }
        guard gesture.state == .changed || gesture.state == .ended else { return }
        let delta = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        movePointer(by: delta, velocity: gesture.velocity(in: view))
    }

    @objc private func handleScrollPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            input.beginScroll()
            if mode == .touch { movePointer(to: macPoint(of: gesture)) }
        case .changed, .ended:
            let delta = gesture.translation(in: view)
            gesture.setTranslation(.zero, in: view)
            let (x, y) = wire(pointer)
            input.scroll(by: delta, x: x, y: y)
        default:
            break
        }
    }

    // MARK: Pointer

    private func movePointer(to point: CGPoint) {
        pointer = clamp(point)
        framebufferView.moveCursor(to: pointer)
        let (x, y) = wire(pointer)
        input.mouseMove(x: x, y: y)
    }

    /// Trackpad-style relative move. `delta` is in phone points; dividing by
    /// the zoom makes the cursor track your finger at any zoom level, with a
    /// little acceleration for fast flicks.
    private func movePointer(by delta: CGPoint, velocity: CGPoint) {
        let speed = hypot(velocity.x, velocity.y)
        let acceleration = 1 + min(speed / 1500, 1.5)
        // With no picture, use one speed whatever the phone's orientation.
        let zoom = noPicture ? 0.6 : max(scrollView.zoomScale, 0.01)
        let step = CGPoint(x: delta.x * acceleration / zoom, y: delta.y * acceleration / zoom)
        let moved = CGPoint(x: pointer.x + step.x, y: pointer.y + step.y)
        if let video {
            // The Mac moves its pointer. This copy is only an estimate, for
            // keeping it in view; the Mac corrects it on changing display.
            video.move(by: step)
            pointer = clamp(moved)
        } else {
            movePointer(to: moved)
        }
        keepPointerVisible()
    }

    private func keepPointerVisible() {
        guard !isFitted else { return }
        let margin = 60 / max(scrollView.zoomScale, 0.01)
        let rect = CGRect(x: pointer.x - margin, y: pointer.y - margin, width: margin * 2, height: margin * 2)
        scrollView.scrollRectToVisible(framebufferView.convert(rect, to: scrollView), animated: false)
    }

    private func click(_ button: VNCMouseButton) {
        let (x, y) = wire(pointer)
        keyInput.forgetText()  // the click may move the Mac's caret
        input.mouseMove(x: x, y: y)
        input.mouseButtonDown(button, x: x, y: y)
        input.mouseButtonUp(button, x: x, y: y)
    }

    private func wire(_ point: CGPoint) -> (UInt16, UInt16) {
        (UInt16(clamping: Int(point.x.rounded())), UInt16(clamping: Int(point.y.rounded())))
    }

    // MARK: Toolbar

    /// The keys and tools share one row. Keep
    /// the finger switches and keyboard toggle reachable in either layout.
    private func installToolbar() {
        func button(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> UIButton {
            var config = UIButton.Configuration.plain()
            config.image = UIImage(systemName: symbol)
            config.baseForegroundColor = .white
            config.contentInsets = .zero
            let button = UIButton(configuration: config, primaryAction: UIAction { _ in action() })
            button.accessibilityLabel = label
            return button
        }

        toolbar.overrideUserInterfaceStyle = .dark
        toolbar.backgroundColor = .black
        toolbar.layer.cornerRadius = 12
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)
        for count in (video == nil ? [1] : [1, 2]) {
            let finger = button("\(count + 1).circle", "\(count + 1)-finger gestures") { [weak self] in
                guard let self else { return }
                self.stickyFingers = self.stickyFingers == count ? 0 : count
                for (number, button) in self.fingerButtons {
                    button.isSelected = number == self.stickyFingers
                }
                self.applyMode()
                self.haptics.impactOccurred()
            }
            finger.accessibilityHint = count == 1 ? "Tap to right-click or drag to scroll" : "Swipe sideways for desktops, up for Mission Control or down for App Exposé"
            finger.configurationUpdateHandler = { button in
                let suffix = button.isSelected ? ".fill" : ""
                button.configuration?.image = UIImage(systemName: "\(count + 1).circle" + suffix)
                button.configuration?.baseForegroundColor = button.isSelected ? .systemCyan : .white
            }
            fingerButtons[count] = finger
        }

        modeButton = button("hand.point.up.left", "Pointer style") { [weak self] in
            guard let self else { return }
            self.mode = self.mode == .trackpad ? .touch : .trackpad
        }
        var tools: [UIView] = []
        if !trackpadOnly {
            tools.append(modeButton)
        }
        updateLockButton()
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(toggleInputLock))
        hold.minimumPressDuration = 1
        lockButton.addGestureRecognizer(hold)
        lockButton.addTarget(self, action: #selector(revealToolbar), for: .touchDown)
        tools.append(lockButton)
        if let video, !trackpadOnly {
            displayButton = button("rectangle.2.swap", "Next display") { video.showNextDisplay() }
            let display = button("display", "Turn display off") { [weak self] in self?.toggleDisplay() }
            display.configurationUpdateHandler = { button in
                button.configuration?.image = UIImage(systemName: video.displayOff ? "rectangle.slash" : "display")
                button.configuration?.baseForegroundColor = video.displayOff ? .systemCyan : .white
                button.accessibilityLabel = video.displayOff ? "Turn display on" : "Turn display off"
            }
            display.addAction(UIAction { [weak display] _ in display?.setNeedsUpdateConfiguration() },
                              for: .primaryActionTriggered)
            tools.append(display)
        }
        if video != nil {
            tools.append(button("slider.horizontal.3", "Mac volume and brightness") { [weak self] in
                self?.toggleSliders()
            })
            installSliderPanel()
            if !trackpadOnly { installMicButton() }
        }
        tools.insert(button("xmark", "Disconnect") { [weak self] in
            self?.vnc?.disconnect()
            self?.video?.disconnect()
        }, at: 0)

        toolsButton.tintColor = .white
        toolsButton.addAction(UIAction { [weak self] _ in
            self?.showingTools.toggle()
            self?.updateToolbar()
        }, for: .touchUpInside)
        keyboardButton.tintColor = .white
        keyboardButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            if self.keyInput.isFirstResponder {
                self.keyInput.resignFirstResponder()
            } else {
                self.keyInput.becomeFirstResponder()
            }
        }, for: .touchUpInside)

        toolbar.addArrangedSubview(keyInput.keyBar)
        toolGroup.distribution = .fillEqually
        for tool in tools { toolGroup.addArrangedSubview(tool) }
        if let displayButton { toolGroup.addArrangedSubview(displayButton) }
        if let micButton { toolGroup.addArrangedSubview(micButton) }
        toolGroup.addArrangedSubview(keyboardButton)
        toolbar.addArrangedSubview(toolGroup)
        toolbar.addArrangedSubview(toolsButton)
        let fingers = [1, 2].compactMap { fingerButtons[$0] }
        for finger in fingers { toolbar.addArrangedSubview(finger) }
        let pinnedWidths = fingers.map {
            $0.widthAnchor.constraint(equalToConstant: 44)
        }

        let safe = view.safeAreaLayoutGuide
        let bottom = view.keyboardLayoutGuide.topAnchor
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
        ])
        sideViewport = [
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.trailingAnchor.constraint(equalTo: toolbar.leadingAnchor),
        ]
        fullViewport = [
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ]
        insetViewport = [
            scrollView.bottomAnchor.constraint(equalTo: toolbar.topAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ]
        bottomLayout = [
            toolbar.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: bottom),
            toolbar.heightAnchor.constraint(equalToConstant: 48),
        ]
        sideLayout = [
            toolbar.topAnchor.constraint(equalTo: safe.topAnchor),
            toolbar.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            toolbar.widthAnchor.constraint(equalToConstant: 48),
        ]
        let toggleWidth = toolsButton.widthAnchor.constraint(equalToConstant: 44)
        toggleWidth.priority = UILayoutPriority(999)
        toggleWidth.isActive = true
        bottomLayout += pinnedWidths
        sideLayout += fingers.map { $0.heightAnchor.constraint(equalToConstant: 40) }
        for button in tools + fingers + [displayButton, micButton].compactMap({ $0 }) {
            (button as? UIButton)?.addTarget(self, action: #selector(revealToolbar), for: .touchDown)
        }
        updateToolbar()

        clipboardStatus.translatesAutoresizingMaskIntoConstraints = false
        clipboardStatus.backgroundColor = UIColor.black.withAlphaComponent(0.85)
        clipboardStatus.textColor = .white
        clipboardStatus.font = .preferredFont(forTextStyle: .footnote)
        clipboardStatus.textAlignment = .center
        clipboardStatus.numberOfLines = 0
        clipboardStatus.isHidden = true
        view.addSubview(clipboardStatus)
        NSLayoutConstraint.activate([
            clipboardStatus.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            clipboardStatus.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
            clipboardStatus.widthAnchor.constraint(lessThanOrEqualTo: scrollView.widthAnchor),
            clipboardStatus.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
        ])
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        updateToolbarPosition()
    }

    private func updateToolbarPosition() {
        let side = !keyInput.isFirstResponder && view.bounds.width > view.bounds.height
        // Watching uses every pixel even while the controls are fading.
        let viewport = fullScreenVideo ? fullViewport : (side ? sideViewport : insetViewport)
        if viewport.first?.isActive == false {
            NSLayoutConstraint.deactivate(fullViewport + sideViewport + insetViewport)
            NSLayoutConstraint.activate(viewport)
        }
        let layout = side ? sideLayout : bottomLayout
        guard layout.first?.isActive == false else { return }
        NSLayoutConstraint.deactivate(side ? bottomLayout : sideLayout)
        toolbar.axis = side ? .vertical : .horizontal
        toolGroup.axis = toolbar.axis
        NSLayoutConstraint.activate(layout)
    }

    private func updateLockButton() {
        lockButton.setImage(UIImage(systemName: inputLocked ? "lock.fill" : "lock.open"), for: .normal)
        lockButton.tintColor = inputLocked ? .systemCyan : .white
        lockButton.accessibilityLabel = inputLocked ? "Unlock input" : "Lock input"
        lockButton.accessibilityHint = "Hold for one second"
    }

    @objc private func toggleInputLock(_ hold: UILongPressGestureRecognizer) {
        guard hold.state == .began else { return }
        if inputLocked {
            // Restore the keyboard without triggering the usual pointer style switch.
            if restoreKeyboard { keyInput.becomeFirstResponder() }
            inputLocked = false
        } else {
            inputLocked = true
            restoreKeyboard = keyInput.isFirstResponder
            keyInput.resignFirstResponder()
            dictation?.stop()
            sliderPanel?.isHidden = true
        }
        video?.inputLocked = inputLocked
        scrollView.isUserInteractionEnabled = !inputLocked
        for item in toolbar.arrangedSubviews where item !== toolGroup {
            item.isUserInteractionEnabled = !inputLocked
        }
        for item in toolGroup.arrangedSubviews where item !== lockButton {
            item.isUserInteractionEnabled = !inputLocked
        }
        updateLockButton()
        updateToolbar()
        revealToolbar()
        haptics.impactOccurred()
    }

    private func updateToolbar() {
        let typing = keyInput.isFirstResponder
        let keys = typing && !showingTools
        keyInput.keyBar.isHidden = !keys
        toolGroup.isHidden = keys
        displayButton?.isHidden = (video?.screen?.displays ?? 0) < 2
        micButton?.isHidden = typing
        toolsButton.isHidden = !typing
        toolsButton.setImage(UIImage(systemName: keys ? "ellipsis.circle" : "laptopcomputer"), for: .normal)
        toolsButton.accessibilityLabel = keys ? "Show Mac controls" : "Show shortcut keys"
        let icon = typing ? "keyboard.chevron.compact.down" : "keyboard"
        keyboardButton.setImage(UIImage(systemName: icon), for: .normal)
        keyboardButton.accessibilityLabel = typing ? "Hide keyboard" : "Show keyboard"
        updateToolbarPosition()
    }

    private func showClipboardStatus(_ text: String) {
        statusFade?.cancel()
        clipboardStatus.text = "  " + text + "  "
        clipboardStatus.isHidden = false
        UIAccessibility.post(notification: .announcement, argument: text)
        statusFade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { self?.clipboardStatus.isHidden = true }
        }
    }

    private func installSliderPanel() {
        func row(_ slider: UISlider, _ label: UILabel, name: String, low: String, high: String,
                 unavailable: String, set: @escaping (Int) -> Void) -> UIView {
            slider.maximumValue = 100
            slider.minimumValueImage = UIImage(systemName: low)
            slider.maximumValueImage = UIImage(systemName: high)
            slider.tintColor = .white
            slider.accessibilityLabel = name
            slider.addAction(UIAction { [weak self, weak slider] _ in
                guard let slider else { return }
                set(Int(slider.value.rounded()))
                self?.scheduleSliderFade()
            }, for: .valueChanged)
            // The countdown starts again when the finger lifts.
            slider.addAction(UIAction { [weak self] _ in self?.scheduleSliderFade() },
                             for: [.touchDown, .touchUpInside, .touchUpOutside, .touchCancel])

            label.text = unavailable
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .white
            label.textAlignment = .center
            label.numberOfLines = 0

            let row = UIStackView(arrangedSubviews: [slider, label])
            row.axis = .vertical
            return row
        }

        let volume = row(volumeSlider, noVolumeLabel, name: "Mac volume",
                         low: "speaker.fill", high: "speaker.wave.3.fill",
                         unavailable: "This Mac output has no volume control") { [weak self] in
            self?.video?.setMacVolume($0)
        }
        let brightness = row(brightnessSlider, noBrightnessLabel, name: "Mac brightness",
                             low: "sun.min.fill", high: "sun.max.fill",
                             unavailable: "No Mac screen with brightness control") { [weak self] in
            self?.video?.setMacBrightness($0)
        }

        let files = UIButton(type: .system)
        files.configuration = .tinted()
        files.configuration?.title = "Mac Files"
        files.configuration?.image = UIImage(systemName: "folder")
        files.configuration?.imagePadding = 8
        files.addAction(UIAction { [weak self] _ in
            guard let self, let link = self.video?.files else { return }
            self.toggleSliders()
            self.keyInput.resignFirstResponder()
            self.present(UIHostingController(rootView: MacFilesView(link: link)), animated: true)
        }, for: .touchUpInside)
        var rows = [volume, brightness]
        if let video, !trackpadOnly {
            let sound = UIButton(type: .system)
            sound.configurationUpdateHandler = { button in
                var config = UIButton.Configuration.tinted()
                // Sound is paused, not forgotten, while the display is off.
                let on = video.soundOn && !video.displayOff
                config.title = on ? "Phone Sound On" : "Phone Sound Off"
                config.image = UIImage(systemName: on ? "speaker.wave.2" : "speaker.slash")
                config.imagePadding = 8
                button.configuration = config
                button.isEnabled = !video.displayOff
            }
            sound.addAction(UIAction { [weak self, weak sound] _ in
                video.soundOn.toggle()
                sound?.setNeedsUpdateConfiguration()
                self?.scheduleSliderFade()
            }, for: .touchUpInside)
            soundButton = sound
            rows.append(sound)
        }
        rows.append(files)
        let stack = UIStackView(arrangedSubviews: rows)
        stack.axis = .vertical
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        let panel = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        panel.layer.cornerRadius = 18
        panel.clipsToBounds = true
        panel.isHidden = true
        panel.translatesAutoresizingMaskIntoConstraints = false
        panel.contentView.addSubview(stack)
        view.addSubview(panel)
        sliderPanel = panel

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: panel.contentView.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: panel.contentView.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: panel.contentView.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: panel.contentView.trailingAnchor, constant: -14),
            panel.widthAnchor.constraint(equalToConstant: 300),
            panel.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            panel.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor, constant: -8),
        ])
    }

    private func toggleSliders() {
        guard let panel = sliderPanel else { return }
        let isShowing = !panel.isHidden && panel.alpha > 0
        sliderFade?.cancel()
        panel.layer.removeAllAnimations()
        panel.isHidden = isShowing
        panel.alpha = 1
        if !isShowing { scheduleSliderFade() }
    }

    /// Fades the sliders away once they have been left alone for a moment.
    private func scheduleSliderFade() {
        sliderFade?.cancel()
        sliderFade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, let panel = self.sliderPanel else { return }
            // A finger holding still on a slider is still using it.
            if self.volumeSlider.isTracking || self.brightnessSlider.isTracking {
                return self.scheduleSliderFade()
            }
            UIView.animate(withDuration: 0.5, delay: 0, options: .allowUserInteraction) {
                panel.alpha = 0
            } completion: { finished in
                if finished, panel.alpha == 0 { panel.isHidden = true }
            }
        }
    }

    private func showMacLevels() {
        func show(_ percent: Int?, on slider: UISlider, or label: UILabel) {
            slider.isHidden = percent == nil
            label.isHidden = percent != nil
            // Don't pull the thumb out from under a finger.
            if let percent, !slider.isTracking { slider.value = Float(percent) }
        }
        show(video?.macVolume, on: volumeSlider, or: noVolumeLabel)
        show(video?.macBrightness, on: brightnessSlider, or: noBrightnessLabel)
    }

    // MARK: Display off

    private func toggleDisplay() {
        guard let video else { return }
        video.displayOff.toggle()
        // Start in trackpad style with nothing to see; the toolbar can switch.
        mode = video.displayOff || !keyInput.isFirstResponder ? .trackpad : .touch
        hint.isHidden = !noPicture
        macPinch.isEnabled = noPicture
        soundButton?.setNeedsUpdateConfiguration()
        updateZoomLimits()
        updateToolbar()
        view.setNeedsLayout()
        revealToolbar()
        haptics.impactOccurred()
    }

    // MARK: Keyboard hidden

    @objc private func revealToolbar() {
        toolbarFade?.cancel()
        toolbar.layer.removeAllAnimations()
        toolbar.alpha = 1
        guard !inputLocked, fullScreenVideo, dictation?.isListening != true, !UIAccessibility.isVoiceOverRunning else { return }
        toolbarFade = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self, self.fullScreenVideo else { return }
            UIView.animate(withDuration: 0.35) { self.toolbar.alpha = 0 }
        }
    }

    private func keyboardDidShowOrHide() {
        guard !inputLocked else { return }
        revealToolbar()
        showingTools = false
        updateToolbar()
        guard let video, !trackpadOnly else { return }
        let hidden = !keyInput.isFirstResponder
        video.holdsPicture = hidden
        if !hidden { dictation?.stop() }
        let style: InputMode = hidden || video.displayOff ? .trackpad : .touch
        if mode != style { mode = style }
    }

    private func installMicButton() {
        let dictation = Dictation()
        self.dictation = dictation

        let button = UIButton(primaryAction: UIAction { [weak dictation] _ in
            guard let dictation else { return }
            dictation.isListening ? dictation.stop() : dictation.start()
        })
        button.configurationUpdateHandler = { [weak dictation] button in
            let listening = dictation?.isListening ?? false
            var config = UIButton.Configuration.filled()
            config.image = UIImage(systemName: listening ? "mic.fill" : "mic")
            config.contentInsets = .zero
            config.baseForegroundColor = .white
            config.baseBackgroundColor = listening ? .systemRed : .clear
            config.cornerStyle = .capsule
            button.configuration = config
            button.accessibilityLabel = listening ? "Stop dictation" : "Dictate"
        }
        micButton = button

        dictation.onText = { [weak self] text in
            guard let self, !self.inputLocked else { return }
            self.keyInput.dictate(text)
        }
        dictation.onMicrophone = { [weak self] in self?.video?.setRecording($0) }
        dictation.onListeningChange = { [weak self, weak button] listening in
            guard let self else { return }
            if !listening { self.keyInput.endDictation() }
            self.revealToolbar()
            self.haptics.impactOccurred()
            button?.setNeedsUpdateConfiguration()
        }
        dictation.onFailure = { [weak self] message in
            let alert = UIAlertController(title: "Dictation", message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "OK", style: .default))
            self?.present(alert, animated: true)
        }
        keyInput.onDictationInterrupted = { [weak dictation] in dictation?.stop() }
    }

    private func installHint() {
        hint.text = trackpadOnly ? "Trackpad\nWatch the Mac's screen" : "Display off"
        hint.isHidden = !noPicture
        hint.numberOfLines = 0
        hint.textAlignment = .center
        hint.textColor = .darkGray
        hint.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(hint, aboveSubview: scrollView)
        NSLayoutConstraint.activate([
            hint.centerXAnchor.constraint(equalTo: scrollView.centerXAnchor),
            hint.centerYAnchor.constraint(equalTo: scrollView.centerYAnchor),
        ])
    }
}

// MARK: - UIScrollViewDelegate

extension RemoteViewController: UIScrollViewDelegate {
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { framebufferView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerContent()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        isFitted = abs(scale - scrollView.minimumZoomScale) < 0.001
    }
}

// MARK: - UIGestureRecognizerDelegate

extension RemoteViewController: UIGestureRecognizerDelegate {
    /// Only the Mac pinch asks: three fingers are a swipe, not a pinch.
    func gestureRecognizerShouldBegin(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer !== macPinch || recognizer.numberOfTouches == 2
    }
}

// MARK: - RemoteDisplay

extension RemoteViewController: RemoteDisplay {
    func framebufferDidChange(_ framebuffer: VNCFramebuffer?) {
        guard let framebuffer else { return }
        contentSizeDidChange(framebuffer.cgSize, cursor: nil)
        framebufferView.setImage(framebuffer.cgImage)
    }

    /// The remote screen appeared or changed size. `cursor` is where the Mac's
    /// pointer is, if known.
    private func contentSizeDidChange(_ size: CGSize, cursor: CGPoint?) {
        let isFirst = framebufferSize == .zero

        // A reconnect reports the same size again; keep the user's zoom then.
        if size != framebufferSize {
            scrollView.zoomScale = 1
            framebufferView.frame = CGRect(origin: .zero, size: size)
            video?.displayLayer.frame = CGRect(origin: .zero, size: size)
            scrollView.contentSize = size
            framebufferSize = size
            isFitted = true
        }

        if let cursor {
            pointer = clamp(cursor)
        } else if isFirst {
            pointer = CGPoint(x: size.width / 2, y: size.height / 2)
            framebufferView.moveCursor(to: pointer)
        } else {
            pointer = clamp(pointer)
        }

        updateZoomLimits()
    }

    func cursorDidChange(_ cursor: VNCCursor) {
        framebufferView.setCursor(cursor)
        framebufferView.moveCursor(to: pointer)
        framebufferView.updateCursorScale(forZoom: scrollView.zoomScale)
    }
}

/// CADisplayLink retains its target; this breaks the cycle.
private final class DisplayLinkProxy: NSObject {
    weak var target: RemoteViewController?
    init(_ target: RemoteViewController) {
        self.target = target
        super.init()
    }
    @objc func tick() { target?.renderIfNeeded() }
}
