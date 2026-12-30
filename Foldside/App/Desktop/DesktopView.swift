import MetalKit
import UIKit

/// The remote desktop surface: Metal rendering, touch/trackpad gestures, pinch zoom,
/// hardware keyboard, mouse/trackpad pointer, and the software keyboard.
@MainActor
final class DesktopView: UIView, UIKeyInput, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {

    // MARK: Public state

    var session: (any RemoteSession)? {
        didSet {
            renderer?.session = session
            renderer?.reset()
            session?.onFrame = { [weak self] in self?.metalView.setNeedsDisplay() }
        }
    }
    let input: InputController
    var inputMode: InputMode = .touch {
        didSet {
            guard inputMode != oldValue else { return }
            // Direct touch sends one and two fingers to the PC, so the gestures that would turn
            // them into a mouse (or a local zoom) are off; three-finger gestures stay.
            let direct = inputMode == .direct
            for g in [tap1, tap2, doubleTap2, pan1, pan2, pinch, longPress] as [UIGestureRecognizer] {
                g.isEnabled = !direct
            }
            if oldValue == .direct { cancelDirectTouches() }
            updateCursorLayer()
        }
    }
    /// Trackpad speed multiplier (1 = default).
    var pointerSpeed: CGFloat = 1
    /// Command (⌘) on a hardware keyboard sends the Windows key (default) or Ctrl.
    var commandSendsControl = false
    /// Called when the user asks for the keyboard via gesture (3-finger tap).
    var onKeyboardToggleRequest: (() -> Void)?
    var onZoomChanged: ((CGFloat) -> Void)?
    /// Called by a hardware-keyboard ⌘V (when ⌘ isn't set to send Ctrl) to paste the phone's clipboard.
    var onPaste: (() -> Void)?

    private(set) var zoom: CGFloat = 1
    private(set) var cursorRemote: CGPoint = .zero

    // MARK: Subviews

    private let metalView = MTKView(frame: .zero)
    private var renderer: DesktopRenderer?
    private let cursorLayer = CALayer()
    private let touchRipple = CAShapeLayer()

    /// Offset of the zoomed desktop from its centered position, in points.
    private var pan: CGPoint = .zero
    private var desktopSize: CGSize = .zero

    // Gesture bookkeeping
    private var dragActive = false
    private var trackpadDragLocked = false
    private var lastPanTranslation: CGPoint = .zero
    private var scrollRemainder: CGPoint = .zero
    private var pinchStartZoom: CGFloat = 1
    private var pinchLastCentroid: CGPoint = .zero
    private var pinchCommitted = false
    private var lastTap: (time: TimeInterval, remote: CGPoint, view: CGPoint)?
    private var pointerButtonsDown: UIEvent.ButtonMask = []
    private var repeatTimer: Timer?

    // Direct touch bookkeeping
    /// Fingers on the glass, whether or not they are being sent.
    private var directFingers = Set<ObjectIdentifier>()
    /// The contact id each finger was sent to the PC with.
    private var directContacts: [ObjectIdentifier: UInt32] = [:]
    /// A third finger landed: the gesture is local until every finger has lifted.
    private var directLocalGesture = false
    /// A single finger that hasn't moved, which may turn out to be a tap (for Focus window).
    private var directTap: (finger: ObjectIdentifier, start: CGPoint, time: TimeInterval, outsideFocus: Bool)?

    // MARK: Init

    init(input: InputController) {
        self.input = input
        super.init(frame: .zero)
        backgroundColor = UIColor(red: 0.04, green: 0.05, blue: 0.07, alpha: 1)
        isMultipleTouchEnabled = true
        clipsToBounds = true

        metalView.isUserInteractionEnabled = false
        metalView.contentScaleFactor = UIScreen.main.scale
        addSubview(metalView)
        renderer = DesktopRenderer(view: metalView)

        cursorLayer.contentsGravity = .resize
        cursorLayer.magnificationFilter = .nearest
        cursorLayer.zPosition = 10
        cursorLayer.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull()]
        layer.addSublayer(cursorLayer)

        touchRipple.fillColor = UIColor.white.withAlphaComponent(0.25).cgColor
        touchRipple.strokeColor = UIColor.white.withAlphaComponent(0.6).cgColor
        touchRipple.lineWidth = 1.5
        touchRipple.opacity = 0
        touchRipple.zPosition = 11
        layer.addSublayer(touchRipple)

        focusMask.fillRule = .evenOdd
        focusMask.fillColor = UIColor.black.withAlphaComponent(0.94).cgColor
        focusMask.zPosition = 5
        focusMask.isHidden = true
        focusMask.actions = ["path": NSNull(), "hidden": NSNull()]
        layer.addSublayer(focusMask)

        installGestures()
        addInteraction(UIPointerInteraction(delegate: self))
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHide(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    // MARK: Keyboard avoidance
    // The software keyboard overlaps the desktop (it doesn't shrink it, which would
    // resize the remote session). Instead we allow panning up and keep the cursor visible.

    private var keyboardInset: CGFloat = 0

    @objc private func keyboardFrameChanged(_ n: Notification) {
        guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect, window != nil else { return }
        let local = convert(end, from: nil)
        let inset = max(0, bounds.maxY - local.minY)
        applyKeyboardInset(local.minY >= bounds.maxY ? 0 : inset)
    }

    @objc private func keyboardWillHide(_ n: Notification) { applyKeyboardInset(0) }

    private func applyKeyboardInset(_ inset: CGFloat) {
        guard abs(inset - keyboardInset) > 0.5 else { return }
        keyboardInset = inset
        if inset > 0 {
            // Lift the area around the cursor above the keyboard.
            let p = remoteToView(cursorRemote)
            let limit = bounds.height - inset - 36
            if p.y > limit { pan.y -= p.y - limit }
        }
        clampPan()
        UIView.animate(withDuration: 0.25) { self.refreshGeometry() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Reported whenever the view's size changes (fold/unfold, rotation, layout switch).
    var onSizeChange: ((CGSize) -> Void)?
    private var lastReportedSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        metalView.frame = bounds
        clampPan()
        refreshGeometry()
        if bounds.size != lastReportedSize, bounds.width > 0, bounds.height > 0 {
            lastReportedSize = bounds.size
            onSizeChange?(bounds.size)
        }
    }

    func setDesktopSize(_ size: CGSize) {
        guard size != desktopSize else { return }
        let first = desktopSize == .zero
        desktopSize = size
        if first { cursorRemote = CGPoint(x: size.width / 2, y: size.height / 2) }
        cursorRemote.x = min(cursorRemote.x, max(0, size.width - 1))
        cursorRemote.y = min(cursorRemote.y, max(0, size.height - 1))
        clampPan()
        refreshGeometry()
    }

    func resetZoom(animated: Bool = true) {
        focusRect = nil
        stopFocusAnimation()
        zoom = 1
        pan = .zero
        refreshGeometry()
        onZoomChanged?(zoom)
    }

    // MARK: Window focus

    /// Called after a tap clicks: with the remote point in touch mode, the cursor in trackpad mode.
    var onClick: ((CGPoint) -> Void)?
    /// A tap on the darkened area around a focused window (no click is sent).
    var onTapOutsideFocus: (() -> Void)?
    /// The focused window, in remote pixels; everything else is darkened.
    private(set) var focusRect: CGRect?
    private let focusMask = CAShapeLayer()
    private var focusLink: CADisplayLink?
    private var focusFrom: (zoom: CGFloat, pan: CGPoint) = (1, .zero)
    private var focusTo: (zoom: CGFloat, pan: CGPoint) = (1, .zero)
    private var focusStart: CFTimeInterval = 0

    /// Zooms so `rect` (remote pixels) fills the view, and darkens the rest. `nil` shows the
    /// whole desktop again.
    func setFocus(_ rect: CGRect?) {
        focusRect = rect
        let fit = fitRect
        guard let r = rect, !fit.isEmpty, desktopSize.width > 0, r.width > 0, r.height > 0 else {
            animateView(to: (1, .zero))
            return
        }
        let s = fit.width / desktopSize.width
        let margin: CGFloat = 4
        let z = min(max(min((bounds.width - margin * 2) / (r.width * s),
                            (bounds.height - margin * 2) / (r.height * s)), 1), 6)
        let w = fit.width * z, h = fit.height * z
        let px = bounds.midX - (bounds.width - w) / 2 - r.midX * w / desktopSize.width
        let py = bounds.midY - (bounds.height - h) / 2 - r.midY * h / desktopSize.height
        animateView(to: (z, CGPoint(x: px, y: py)))
    }

    private func animateView(to target: (zoom: CGFloat, pan: CGPoint)) {
        stopFocusAnimation()
        focusFrom = (zoom, pan)
        focusTo = target
        focusStart = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(focusStep))
        link.add(to: .main, forMode: .common)
        focusLink = link
    }

    @objc private func focusStep() {
        let t = min(1, (CACurrentMediaTime() - focusStart) / 0.24)
        let e = 1 - pow(1 - t, 3)
        zoom = focusFrom.zoom + (focusTo.zoom - focusFrom.zoom) * e
        pan = CGPoint(x: focusFrom.pan.x + (focusTo.pan.x - focusFrom.pan.x) * e,
                      y: focusFrom.pan.y + (focusTo.pan.y - focusFrom.pan.y) * e)
        if t >= 1 {
            clampPan()
            stopFocusAnimation()
        }
        refreshGeometry()
        onZoomChanged?(zoom)
    }

    private func stopFocusAnimation() {
        focusLink?.invalidate()
        focusLink = nil
    }

    private func updateFocusMask() {
        guard let r = focusRect, desktopSize.width > 0 else {
            focusMask.isHidden = true
            return
        }
        let o = remoteToView(r.origin)
        let hole = CGRect(x: o.x, y: o.y, width: r.width * displayScale, height: r.height * displayScale)
        let path = UIBezierPath(rect: bounds.insetBy(dx: -2, dy: -2))
        path.append(UIBezierPath(roundedRect: hole, cornerRadius: 6))
        focusMask.frame = bounds
        focusMask.path = path.cgPath
        focusMask.isHidden = false
    }

    // MARK: Geometry

    /// Desktop rectangle at zoom 1 (aspect fit, centered).
    private var fitRect: CGRect {
        guard desktopSize.width > 0, desktopSize.height > 0, bounds.width > 0, bounds.height > 0 else { return .zero }
        let s = min(bounds.width / desktopSize.width, bounds.height / desktopSize.height)
        let w = desktopSize.width * s, h = desktopSize.height * s
        return CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }

    /// Desktop rectangle as currently displayed (zoom + pan applied).
    private var displayRect: CGRect {
        let fit = fitRect
        guard !fit.isEmpty else { return .zero }
        let w = fit.width * zoom, h = fit.height * zoom
        return CGRect(x: (bounds.width - w) / 2 + pan.x, y: (bounds.height - h) / 2 + pan.y, width: w, height: h)
    }

    /// View points per remote pixel.
    private var displayScale: CGFloat {
        desktopSize.width > 0 ? displayRect.width / desktopSize.width : 1
    }

    private func clampPan() {
        let fit = fitRect
        guard !fit.isEmpty else { pan = .zero; return }
        let w = fit.width * zoom, h = fit.height * zoom
        let maxX = max(0, (w - bounds.width) / 2)
        pan.x = min(max(pan.x, -maxX), maxX)
        // Vertical: the desktop's top edge may range so its bottom can sit above the keyboard.
        let centeredTop = (bounds.height - h) / 2
        let available = bounds.height - keyboardInset
        let highestTop = min(available - h, centeredTop)   // pushed up as far as needed
        let lowestTop = max(0, centeredTop)                // never below centered / top of screen
        let top = min(max(centeredTop + pan.y, highestTop), lowestTop)
        pan.y = top - centeredTop
    }

    func viewToRemote(_ p: CGPoint) -> CGPoint {
        Self.remotePoint(p, displayRect: displayRect, desktopSize: desktopSize)
    }

    /// A point in the view as remote framebuffer pixels, given where the desktop is drawn.
    /// Points outside the picture land on its nearest edge.
    static func remotePoint(_ p: CGPoint, displayRect r: CGRect, desktopSize: CGSize) -> CGPoint {
        guard r.width > 0, r.height > 0 else { return .zero }
        let x = (p.x - r.minX) / r.width * desktopSize.width
        let y = (p.y - r.minY) / r.height * desktopSize.height
        return CGPoint(x: min(max(x, 0), desktopSize.width - 1), y: min(max(y, 0), desktopSize.height - 1))
    }

    func remoteToView(_ p: CGPoint) -> CGPoint {
        let r = displayRect
        return CGPoint(x: r.minX + p.x * displayScale, y: r.minY + p.y * displayScale)
    }

    private func refreshGeometry() {
        renderer?.destinationRect = displayRect
        metalView.setNeedsDisplay()
        updateCursorLayer()
        updateFocusMask()
    }

    // MARK: Cursor

    private static let defaultArrow: CGImage = {
        let size = CGSize(width: 12, height: 19)
        let r = UIGraphicsImageRenderer(size: size, format: {
            let f = UIGraphicsImageRendererFormat()
            f.scale = 2
            return f
        }())
        return r.image { ctx in
            let p = UIBezierPath()
            p.move(to: CGPoint(x: 0.5, y: 0.5))
            p.addLine(to: CGPoint(x: 0.5, y: 16.5))
            p.addLine(to: CGPoint(x: 4.5, y: 12.8))
            p.addLine(to: CGPoint(x: 7.2, y: 18.5))
            p.addLine(to: CGPoint(x: 9.4, y: 17.5))
            p.addLine(to: CGPoint(x: 6.8, y: 12))
            p.addLine(to: CGPoint(x: 11.5, y: 12))
            p.close()
            UIColor.white.setFill()
            p.fill()
            UIColor.black.setStroke()
            p.lineWidth = 1
            p.stroke()
            _ = ctx
        }.cgImage!
    }()

    /// Pointer drawn by the app on top of the stream, so it stays easy to see when the PC's
    /// own pointer (drawn into the video) is shrunk with the picture. Height in points; 0 = off.
    static let pointerSizeKey = "pointer.size"
    private var overlayPointerHeight: CGFloat {
        CGFloat(UserDefaults.standard.object(forKey: Self.pointerSizeKey) as? Double ?? 26)
    }
    private var bigArrowCache: (height: CGFloat, image: CGImage)?

    private func bigArrow(height: CGFloat) -> CGImage {
        if let c = bigArrowCache, c.height == height { return c.image }
        let s = height / 19
        let pad: CGFloat = 4
        let size = CGSize(width: 12 * s + pad * 2, height: 19 * s + pad * 2)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            let p = UIBezierPath()
            let pts: [(CGFloat, CGFloat)] = [(0.5, 0.5), (0.5, 16.5), (4.5, 12.8), (7.2, 18.5), (9.4, 17.5), (6.8, 12), (11.5, 12)]
            p.move(to: CGPoint(x: pad + pts[0].0 * s, y: pad + pts[0].1 * s))
            for q in pts.dropFirst() { p.addLine(to: CGPoint(x: pad + q.0 * s, y: pad + q.1 * s)) }
            p.close()
            ctx.cgContext.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: UIColor.black.withAlphaComponent(0.55).cgColor)
            UIColor.white.setFill()
            p.fill()
            ctx.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.black.setStroke()
            p.lineWidth = max(1.2, s * 0.9)
            p.lineJoinStyle = .round
            p.stroke()
        }.cgImage!
        bigArrowCache = (height, image)
        return image
    }

    func updateCursorLayer() {
        // Direct touch has no pointer of its own to draw: Windows hides its pointer for touch.
        guard let session, desktopSize != .zero, inputMode != .direct else { cursorLayer.isHidden = true; return }
        let image: CGImage
        var hotspot = CGPoint.zero
        var pixelSize: CGSize
        switch session.cursor {
        case .hidden:
            let h = overlayPointerHeight
            guard h > 0, session.phase == .connected else {
                cursorLayer.isHidden = true
                return
            }
            let arrow = bigArrow(height: h)
            let tip = remoteToView(cursorRemote)
            let pad: CGFloat = 4
            let size = CGSize(width: CGFloat(arrow.width) / 3, height: CGFloat(arrow.height) / 3)
            cursorLayer.isHidden = false
            cursorLayer.contents = arrow
            cursorLayer.contentsScale = 3
            cursorLayer.magnificationFilter = .linear
            cursorLayer.bounds = CGRect(origin: .zero, size: size)
            cursorLayer.anchorPoint = .zero
            cursorLayer.position = CGPoint(x: tip.x - pad - 0.5 * h / 19, y: tip.y - pad - 0.5 * h / 19)
            return
        case .systemDefault:
            image = Self.defaultArrow
            pixelSize = CGSize(width: 12, height: 19)
        case let .image(img, hs):
            image = img
            hotspot = hs
            pixelSize = CGSize(width: img.width, height: img.height)
        }
        // Remote cursors are sized for the remote DPI; scale with the desktop but keep them findable.
        var scale = displayScale
        if case .systemDefault = session.cursor { scale = 1 }
        let minHeight: CGFloat = inputMode == .trackpad ? 18 : 14
        if pixelSize.height * scale < minHeight { scale = minHeight / pixelSize.height }
        let size = CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
        let tip = remoteToView(cursorRemote)
        cursorLayer.isHidden = false
        cursorLayer.contents = image
        cursorLayer.bounds = CGRect(origin: .zero, size: size)
        cursorLayer.anchorPoint = .zero
        cursorLayer.position = CGPoint(x: tip.x - hotspot.x * scale, y: tip.y - hotspot.y * scale)
    }

    private func ripple(at p: CGPoint, radius: CGFloat = 18) {
        touchRipple.path = UIBezierPath(ovalIn: CGRect(x: p.x - radius, y: p.y - radius,
                                                        width: radius * 2, height: radius * 2)).cgPath
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = 1
        a.toValue = 0
        a.duration = 0.35
        touchRipple.add(a, forKey: "ripple")
    }

    /// Keep the cursor on screen when zoomed (trackpad mode).
    private func followCursor() {
        guard zoom > 1.01 else { return }
        let p = remoteToView(cursorRemote)
        let margin: CGFloat = 40
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < margin { dx = margin - p.x } else if p.x > bounds.width - margin { dx = bounds.width - margin - p.x }
        if p.y < margin { dy = margin - p.y } else if p.y > bounds.height - margin { dy = bounds.height - margin - p.y }
        if dx != 0 || dy != 0 {
            pan.x += dx
            pan.y += dy
            clampPan()
            refreshGeometry()
        }
    }

    // MARK: Gestures

    private lazy var tap1 = UITapGestureRecognizer(target: self, action: #selector(handleTap1(_:)))
    private lazy var tap2 = UITapGestureRecognizer(target: self, action: #selector(handleTap2(_:)))
    private lazy var tap3 = UITapGestureRecognizer(target: self, action: #selector(handleTap3(_:)))
    private lazy var doubleTap2 = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap2(_:)))
    private lazy var pan1 = UIPanGestureRecognizer(target: self, action: #selector(handlePan1(_:)))
    private lazy var pan2 = UIPanGestureRecognizer(target: self, action: #selector(handlePan2(_:)))
    private lazy var pan3 = UIPanGestureRecognizer(target: self, action: #selector(handlePan3(_:)))
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
    private lazy var longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
    private lazy var scrollWheel = UIPanGestureRecognizer(target: self, action: #selector(handleScrollWheel(_:)))
    private lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover(_:)))

    private func installGestures() {
        let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        tap2.numberOfTouchesRequired = 2
        tap3.numberOfTouchesRequired = 3
        doubleTap2.numberOfTouchesRequired = 2
        doubleTap2.numberOfTapsRequired = 2
        tap2.require(toFail: doubleTap2)
        pan1.maximumNumberOfTouches = 1
        pan2.minimumNumberOfTouches = 2
        pan2.maximumNumberOfTouches = 2
        pan3.minimumNumberOfTouches = 3
        // Lifts reach the view straight away, so a finger sent to the PC in Direct touch mode
        // comes up when it does rather than once these have decided it wasn't theirs.
        tap3.delaysTouchesEnded = false
        pan3.delaysTouchesEnded = false
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 12

        for g in [tap1, tap2, tap3, doubleTap2, pan1, pan2, pan3, pinch, longPress] as [UIGestureRecognizer] {
            g.allowedTouchTypes = direct
            g.delegate = self
            addGestureRecognizer(g)
        }
        // Mouse wheel / trackpad two-finger scroll from a connected pointing device.
        scrollWheel.allowedScrollTypesMask = .all
        scrollWheel.allowedTouchTypes = []
        scrollWheel.delegate = self
        addGestureRecognizer(scrollWheel)
        addGestureRecognizer(hover)
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Pinch and two-finger scroll run together; the pinch "commits" once the fingers spread.
        (g === pinch && other === pan2) || (g === pan2 && other === pinch)
            || (g === longPress && other === pan1) || (g === pan1 && other === longPress)
    }

    @objc private func handleTap1(_ g: UITapGestureRecognizer) {
        guard session != nil else { return }
        becomeFirstResponderIfNeeded()
        let loc = g.location(in: self)
        switch inputMode {
        case .touch:
            if let f = focusRect, !f.insetBy(dx: -6, dy: -6).contains(viewToRemote(loc)) {
                onTapOutsideFocus?()
                return
            }
            var remote = viewToRemote(loc)
            // Make double-clicks land on the same remote pixel even with shaky taps.
            let now = CACurrentMediaTime()
            if let last = lastTap, now - last.time < 0.45, hypot(loc.x - last.view.x, loc.y - last.view.y) < 24 {
                remote = last.remote
            }
            lastTap = (now, remote, loc)
            cursorRemote = remote
            input.withModifiers { session?.click(.left, at: remote) }
            ripple(at: loc)
            onClick?(remote)
        case .trackpad:
            input.withModifiers { session?.click(.left, at: cursorRemote) }
            ripple(at: remoteToView(cursorRemote), radius: 12)
            onClick?(cursorRemote)
        case .direct:
            break // fingers go to the PC as touches (see Direct touch below)
        }
        updateCursorLayer()
    }

    @objc private func handleTap2(_ g: UITapGestureRecognizer) {
        let point: CGPoint
        if inputMode == .touch {
            point = viewToRemote(g.location(in: self))
            cursorRemote = point
        } else {
            point = cursorRemote
        }
        input.withModifiers { session?.click(.right, at: point) }
        ripple(at: remoteToView(point), radius: 22)
        updateCursorLayer()
    }

    @objc private func handleTap3(_ g: UITapGestureRecognizer) {
        onKeyboardToggleRequest?()
    }

    @objc private func handleDoubleTap2(_ g: UITapGestureRecognizer) {
        // Two-finger double tap: toggle between fit and 2× at the tap location.
        if zoom > 1.01 {
            resetZoom()
        } else {
            setZoom(2, anchor: g.location(in: self))
        }
    }

    func setZoom(_ newZoom: CGFloat, anchor: CGPoint) {
        let remoteAnchor = viewToRemote(anchor)
        zoom = min(max(newZoom, 1), 6)
        // Keep the remote point under the anchor fixed.
        let after = remoteToView(remoteAnchor)
        pan.x += anchor.x - after.x
        pan.y += anchor.y - after.y
        clampPan()
        refreshGeometry()
        onZoomChanged?(zoom)
    }

    @objc private func handlePan1(_ g: UIPanGestureRecognizer) {
        guard let session else { return }
        let loc = g.location(in: self)
        switch inputMode {
        case .touch:
            switch g.state {
            case .began:
                // Start the drag where the finger first landed, not where the pan was recognized.
                let start = CGPoint(x: loc.x - g.translation(in: self).x, y: loc.y - g.translation(in: self).y)
                let remote = viewToRemote(start)
                cursorRemote = remote
                session.move(to: remote)
                session.button(.left, down: true, at: remote)
                dragActive = true
                cursorRemote = viewToRemote(loc)
                session.move(to: cursorRemote)
            case .changed:
                cursorRemote = viewToRemote(loc)
                session.move(to: cursorRemote)
            case .ended, .cancelled, .failed:
                if dragActive {
                    session.button(.left, down: false, at: cursorRemote)
                    dragActive = false
                }
            default: break
            }
        case .trackpad:
            switch g.state {
            case .began:
                lastPanTranslation = .zero
            case .changed:
                let t = g.translation(in: self)
                let d = CGPoint(x: t.x - lastPanTranslation.x, y: t.y - lastPanTranslation.y)
                lastPanTranslation = t
                let v = g.velocity(in: self)
                moveCursorRelative(by: d, velocity: hypot(v.x, v.y))
            case .ended, .cancelled, .failed:
                if trackpadDragLocked {
                    session.button(.left, down: false, at: cursorRemote)
                    trackpadDragLocked = false
                }
            default: break
            }
        case .direct:
            // The mode changed in the middle of a drag: let go of the button.
            if dragActive || trackpadDragLocked {
                session.button(.left, down: false, at: cursorRemote)
                dragActive = false
                trackpadDragLocked = false
            }
        }
        updateCursorLayer()
    }

    /// Relative pointer motion with gentle acceleration. `d` in view points.
    func moveCursorRelative(by d: CGPoint, velocity: CGFloat) {
        guard let session, desktopSize != .zero else { return }
        let accel = 1 + min(max((velocity - 150) / 700, 0), 2.2)
        // At zoom 1, move about as fast as the finger relative to the visible desktop; slow down when zoomed.
        let base = 1 / max(displayScale, 0.01) * pointerSpeed * (zoom > 1 ? 0.85 : 1)
        cursorRemote.x = min(max(cursorRemote.x + d.x * base * accel, 0), desktopSize.width - 1)
        cursorRemote.y = min(max(cursorRemote.y + d.y * base * accel, 0), desktopSize.height - 1)
        session.move(to: cursorRemote)
        followCursor()
        updateCursorLayer()
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard let session else { return }
        switch (inputMode, g.state) {
        case (.touch, .began):
            // Long press = right click (with a tick so you know it happened).
            let remote = viewToRemote(g.location(in: self))
            cursorRemote = remote
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            input.withModifiers { session.click(.right, at: remote) }
            ripple(at: g.location(in: self), radius: 26)
        case (.trackpad, .began):
            // Long press then slide = drag (hold the left button).
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            session.button(.left, down: true, at: cursorRemote)
            trackpadDragLocked = true
        case (.trackpad, .ended), (.trackpad, .cancelled):
            if trackpadDragLocked && pan1.state != .changed && pan1.state != .began {
                session.button(.left, down: false, at: cursorRemote)
                trackpadDragLocked = false
            }
        default: break
        }
        updateCursorLayer()
    }

    @objc private func handlePan2(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            lastPanTranslation = .zero
            scrollRemainder = .zero
        case .changed:
            if pinchCommitted { return }
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - lastPanTranslation.x, y: t.y - lastPanTranslation.y)
            lastPanTranslation = t
            scroll(byPoints: d, at: inputMode == .touch ? viewToRemote(g.location(in: self)) : cursorRemote)
        default: break
        }
    }

    /// Natural scrolling: content follows the fingers. 120 = one wheel notch.
    func scroll(byPoints d: CGPoint, at remote: CGPoint) {
        guard let session else { return }
        let unitsPerPoint: CGFloat = 4
        scrollRemainder.x += d.x * unitsPerPoint
        scrollRemainder.y += d.y * unitsPerPoint
        let sx = Int(scrollRemainder.x / 10) * 10
        let sy = Int(scrollRemainder.y / 10) * 10
        scrollRemainder.x -= CGFloat(sx)
        scrollRemainder.y -= CGFloat(sy)
        if sx != 0 || sy != 0 {
            input.withModifiers { session.scroll(dx: sx, dy: sy, at: remote) }
        }
    }

    @objc private func handlePan3(_ g: UIPanGestureRecognizer) {
        // Three fingers move the zoomed view around without touching the remote mouse.
        guard g.state == .changed else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        pan.x += t.x
        pan.y += t.y
        clampPan()
        refreshGeometry()
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began:
            pinchStartZoom = zoom
            pinchLastCentroid = g.location(in: self)
            pinchCommitted = false
        case .changed:
            if !pinchCommitted && abs(log(g.scale)) > 0.08 { pinchCommitted = true }
            guard pinchCommitted, g.numberOfTouches >= 2 else { return }
            let c = g.location(in: self)
            let remoteAnchor = viewToRemote(pinchLastCentroid)
            zoom = min(max(pinchStartZoom * g.scale, 1), 6)
            let after = remoteToView(remoteAnchor)
            pan.x += c.x - after.x
            pan.y += c.y - after.y
            pinchLastCentroid = c
            clampPan()
            refreshGeometry()
        case .ended, .cancelled, .failed:
            if pinchCommitted { onZoomChanged?(zoom) }
            pinchCommitted = false
        default: break
        }
    }

    // MARK: Pointing devices (Bluetooth mouse / trackpad)

    @objc private func handleHover(_ g: UIHoverGestureRecognizer) {
        guard let session, g.state == .changed || g.state == .began else { return }
        cursorRemote = viewToRemote(g.location(in: self))
        session.move(to: cursorRemote)
        updateCursorLayer()
    }

    @objc private func handleScrollWheel(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            lastPanTranslation = .zero
            scrollRemainder = .zero
        case .changed:
            let t = g.translation(in: self)
            let d = CGPoint(x: t.x - lastPanTranslation.x, y: t.y - lastPanTranslation.y)
            lastPanTranslation = t
            scroll(byPoints: d, at: cursorRemote)
        default: break
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        handlePointerButtons(touches, event: event)
        directTouchesBegan(touches)
        super.touchesBegan(touches, with: event)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let t = touches.first(where: { $0.type == .indirectPointer }), let session {
            cursorRemote = viewToRemote(t.location(in: self))
            session.move(to: cursorRemote)
            updateCursorLayer()
        }
        directTouchesMoved(touches)
        super.touchesMoved(touches, with: event)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        handlePointerButtons(touches, event: event)
        directTouchesFinished(touches, cancelled: false)
        super.touchesEnded(touches, with: event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        handlePointerButtons(touches, event: event)
        directTouchesFinished(touches, cancelled: true)
        super.touchesCancelled(touches, with: event)
    }

    // MARK: Direct touch
    // Each finger is sent to the PC as a touch contact, so Windows behaves as if the phone were
    // its touchscreen: one finger flick-scrolls, two pinch inside the PC's app. The mouse
    // gestures are switched off in this mode (see `inputMode`), so nothing is sent twice. Three
    // fingers stay local: when the third lands, the contacts already sent are taken back.

    /// Contact ids are small and reused, as a touchscreen's are.
    private func freeDirectContactID() -> UInt32 {
        let used = Set(directContacts.values)
        var id: UInt32 = 0
        while used.contains(id) { id += 1 }
        return id
    }

    private func directTouchesBegan(_ touches: Set<UITouch>) {
        let fingers = touches.filter { $0.type == .direct }
        guard inputMode == .direct, !fingers.isEmpty else { return }
        becomeFirstResponderIfNeeded()
        // A finger added while three are already panning the view belongs to that pan.
        if pan3.state == .began || pan3.state == .changed { return }
        let alone = directFingers.isEmpty && fingers.count == 1
        for t in fingers { directFingers.insert(ObjectIdentifier(t)) }
        if directFingers.count >= 3 {
            if !directLocalGesture {
                directLocalGesture = true
                directTap = nil
                directContacts.removeAll()
                session?.cancelTouches()
            }
            return
        }
        guard !directLocalGesture, let session else { return }
        directTap = nil
        if alone, let t = fingers.first {
            let loc = t.location(in: self)
            // With a window focused, a tap on the darkened area around it shows the whole desktop
            // again and isn't sent to the PC, as in Touch mode.
            let outside = focusRect.map { !$0.insetBy(dx: -6, dy: -6).contains(viewToRemote(loc)) } ?? false
            directTap = (ObjectIdentifier(t), loc, CACurrentMediaTime(), outside)
            if outside { return }
        }
        for t in fingers {
            let id = freeDirectContactID()
            directContacts[ObjectIdentifier(t)] = id
            let remote = viewToRemote(t.location(in: self))
            cursorRemote = remote
            session.touch(.down, id: id, at: remote, pressure: 0)
        }
    }

    private func directTouchesMoved(_ touches: Set<UITouch>) {
        guard inputMode == .direct, !directFingers.isEmpty else { return }
        for t in touches {
            let finger = ObjectIdentifier(t)
            let loc = t.location(in: self)
            if let tap = directTap, tap.finger == finger, hypot(loc.x - tap.start.x, loc.y - tap.start.y) > 12 {
                // Too far to be a tap. One that began on the darkened area does nothing.
                directTap = nil
            }
            guard let id = directContacts[finger] else { continue }
            let remote = viewToRemote(loc)
            cursorRemote = remote
            session?.touch(.move, id: id, at: remote, pressure: 0)
        }
    }

    private func directTouchesFinished(_ touches: Set<UITouch>, cancelled: Bool) {
        guard !directFingers.isEmpty else { return }
        for t in touches {
            let finger = ObjectIdentifier(t)
            guard directFingers.remove(finger) != nil else { continue }
            let tap = directTap?.finger == finger ? directTap : nil
            if tap != nil { directTap = nil }
            if let id = directContacts.removeValue(forKey: finger) {
                let remote = viewToRemote(t.location(in: self))
                session?.touch(cancelled ? .cancel : .up, id: id, at: remote, pressure: 0)
                // A quick tap also counts as a click for Focus window.
                if let tap, !cancelled, CACurrentMediaTime() - tap.time < 0.5 { onClick?(remote) }
            } else if let tap, tap.outsideFocus, !cancelled, CACurrentMediaTime() - tap.time < 0.5 {
                onTapOutsideFocus?()
            }
        }
        if directFingers.isEmpty { directLocalGesture = false }
    }

    /// Takes back every contact sent to the PC (the mode changed while fingers were down).
    private func cancelDirectTouches() {
        if !directContacts.isEmpty { session?.cancelTouches() }
        directContacts.removeAll()
        directFingers.removeAll()
        directTap = nil
        directLocalGesture = false
    }

    private func handlePointerButtons(_ touches: Set<UITouch>, event: UIEvent?) {
        guard let session, let t = touches.first(where: { $0.type == .indirectPointer }) else { return }
        becomeFirstResponderIfNeeded()
        cursorRemote = viewToRemote(t.location(in: self))
        let now = event?.buttonMask ?? []
        let pairs: [(UIEvent.ButtonMask, MouseButton)] = [(.primary, .left), (.secondary, .right), (.button(3), .middle)]
        for (mask, button) in pairs {
            let was = pointerButtonsDown.contains(mask), isDown = now.contains(mask)
            if was != isDown { session.button(button, down: isDown, at: cursorRemote) }
        }
        pointerButtonsDown = now
        updateCursorLayer()
    }

    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        .hidden() // the remote cursor is drawn instead
    }

    // MARK: Keyboard

    /// When false we still take hardware key presses, but no on-screen keyboard appears.
    var softwareKeyboardVisible = false {
        didSet {
            guard softwareKeyboardVisible != oldValue else { return }
            if isFirstResponder { reloadInputViews() } else { becomeFirstResponder() }
        }
    }
    var keyStrip: UIView?

    private let emptyInputView = UIView(frame: .zero)

    override var canBecomeFirstResponder: Bool { true }
    override var inputView: UIView? { softwareKeyboardVisible ? nil : emptyInputView }
    override var inputAccessoryView: UIView? { softwareKeyboardVisible ? keyStrip : nil }

    func becomeFirstResponderIfNeeded() {
        if !isFirstResponder { becomeFirstResponder() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() } }
    }

    var hasText: Bool { true }
    func insertText(_ text: String) { input.insert(text) }
    func deleteBackward() { input.tap(Scancode.backspace) }

    var autocorrectionType: UITextAutocorrectionType = .no
    var autocapitalizationType: UITextAutocapitalizationType = .none
    var spellCheckingType: UITextSpellCheckingType = .no
    var smartQuotesType: UITextSmartQuotesType = .no
    var smartDashesType: UITextSmartDashesType = .no
    var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    var keyboardType: UIKeyboardType = .asciiCapable
    var returnKeyType: UIReturnKeyType = .default
    var keyboardAppearance: UIKeyboardAppearance = .dark

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key else { unhandled.insert(press); continue }
            // ⌘V pastes the phone's clipboard into the PC. Skip it when ⌘ is set to send Ctrl
            // (then ⌘V is a plain Ctrl+V), and shadow Win+V only while a paste handler is wired.
            if !commandSendsControl, key.keyCode == .keyboardV,
               key.modifierFlags.contains(.command), let onPaste {
                // Lift the held ⌘ (sent as the Windows key) so the text isn't typed with Win down.
                input.hardwareUp(Scancode.lwin)
                input.hardwareUp(Scancode.rwin)
                onPaste()
                continue
            }
            guard let sc = scancode(for: key) else { unhandled.insert(press); continue }
            input.hardwareDown(sc)
            startRepeat(for: sc)
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var unhandled = Set<UIPress>()
        for press in presses {
            guard let key = press.key, let sc = scancode(for: key) else { unhandled.insert(press); continue }
            stopRepeat(for: sc)
            input.hardwareUp(sc)
        }
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    private func scancode(for key: UIKey) -> UInt32? {
        let usage = key.keyCode.rawValue
        if commandSendsControl {
            if usage == 0xE3 { return Scancode.lctrl }
            if usage == 0xE7 { return Scancode.rctrl }
        }
        return Scancode.fromHID(usage)
    }

    private var repeatingScancode: UInt32?

    private func startRepeat(for sc: UInt32) {
        let modifiers: Set<UInt32> = [Scancode.lctrl, Scancode.rctrl, Scancode.lshift, Scancode.rshift,
                                      Scancode.lalt, Scancode.ralt, Scancode.lwin, Scancode.rwin, Scancode.capsLock]
        guard !modifiers.contains(sc) else { return }
        repeatTimer?.invalidate()
        repeatingScancode = sc
        // iOS doesn't deliver key repeats as presses, so the app repeats held keys itself.
        repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.42, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.repeatingScancode == sc else { return }
                self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 28, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self, self.repeatingScancode == sc else { return }
                        self.session?.key(sc, down: true)
                    }
                }
            }
        }
    }

    private func stopRepeat(for sc: UInt32) {
        if repeatingScancode == sc {
            repeatTimer?.invalidate()
            repeatTimer = nil
            repeatingScancode = nil
        }
    }

    override func resignFirstResponder() -> Bool {
        repeatTimer?.invalidate()
        repeatingScancode = nil
        input.releaseHardwareKeys()
        return super.resignFirstResponder()
    }
}
