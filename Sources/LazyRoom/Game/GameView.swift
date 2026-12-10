import MetalKit
import SwiftUI

/// The 3D view. Runs its display loop only while something is animating and
/// sleeps (zero GPU work) the rest of the time.
final class GameView: MTKView {
    let game: GameState
    private(set) var renderer: Renderer!
    private var downPoint: NSPoint?
    private var dragKind: DragKind = .none
    private var lastDrag: NSPoint = .zero
    private var occlusionObserver: NSObjectProtocol?
    private var keyObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var keyUpMonitor: Any?
    private var throwingWithMouse = false
    private var firingWithMouse = false
    private(set) var mouseCaptured = false
    private var skipNextLook = false
    /// Drives drawing. A display link from the view follows whatever screen the window is on
    /// (60 Hz laptop panel, 120 Hz ProMotion, 144 Hz monitor) and can change rate instantly.
    private var link: CADisplayLink?
    private var linkFPS = 0
    /// While the window is hidden nothing is drawn, but the game still ticks slowly so walks
    /// finish, the final "stopped" pose goes out, and race clocks keep running.
    private var hiddenTimer: Timer?

    private enum DragKind { case none, orbit, item(UInt32, SIMD2<Float>) }

    init?(game: GameState) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.game = game
        super.init(frame: .zero, device: device)
        guard let r = Renderer(device: device) else { return nil }
        renderer = r
        r.game = game
        r.view = self
        delegate = r
        colorPixelFormat = .bgra8Unorm
        depthStencilPixelFormat = .invalid
        sampleCount = 1
        framebufferOnly = true
        autoResizeDrawable = false
        presentsWithTransaction = false
        // MTKView's own loop stays off: the display link below calls draw() itself.
        isPaused = true
        enableSetNeedsDisplay = false
        game.view = self
        applySettings()
        // Stuck-key fix: a key-up can be delivered to another window (e.g. the Colors
        // panel a color picker opens) or swallowed while ⌘ is held. Watch every key-up
        // in the app, not just the ones that reach this view.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyUp, .flagsChanged]) { [weak self] e in
            guard let self else { return e }
            if e.type == .keyUp {
                self.game.keyReleased(e.keyCode)
            } else if e.modifierFlags.contains(.command) {
                // While ⌘ is down macOS doesn't send key-ups for letter keys, so a key let go
                // during a ⌘-shortcut would stay "held" and the avatar would keep walking.
                self.game.forgetHeldKeys()      // T's key-up won't come either
            }
            if e.type == .flagsChanged { self.game.wake() }   // crouching has to work from a standstill
            return e
        }
        // The real answer to "is that key still down?", asked every tick (see pollHeldKeys).
        game.keyIsDown = { CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0)) }
    }

    required init(coder: NSCoder) { fatalError() }

    deinit {
        link?.invalidate()
        hiddenTimer?.invalidate()
        if let o = occlusionObserver { NotificationCenter.default.removeObserver(o) }
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        if let m = keyUpMonitor { NSEvent.removeMonitor(m) }
        if mouseCaptured {
            CGAssociateMouseAndMouseCursorPosition(1)
            NSCursor.unhide()
        }
    }

    // MARK: First-person mouse look (pointer lock)

    /// Hides and locks the cursor so plain mouse movement turns the view, like
    /// most first-person games. Clicking the view captures; Esc releases.
    func captureMouse() {
        guard !mouseCaptured, game.wantsMouseCapture,
              let w = window, w.isKeyWindow, NSApp.isActive else { return }
        w.makeFirstResponder(self)
        w.acceptsMouseMovedEvents = true
        // Park the (hidden) cursor in the middle of the view so it reappears there.
        let center = w.convertPoint(toScreen: convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil))
        let screenTop = NSScreen.screens.first?.frame.maxY ?? 0
        // By default macOS ignores mouse input for 0.25 s after a warp; we want none of that.
        CGEventSource(stateID: .combinedSessionState)?.localEventsSuppressionInterval = 0
        CGWarpMouseCursorPosition(CGPoint(x: center.x, y: screenTop - center.y))
        CGAssociateMouseAndMouseCursorPosition(0)
        NSCursor.hide()
        mouseCaptured = true
        skipNextLook = true   // the warp can produce one bogus delta
        game.mouseCaptured = true
    }

    func releaseMouse() {
        guard mouseCaptured else { return }
        CGAssociateMouseAndMouseCursorPosition(1)
        NSCursor.unhide()
        mouseCaptured = false
        game.mouseCaptured = false
    }

    /// Called when first-person or edit mode changes.
    func updateMouseCapture() {
        if game.wantsMouseCapture { captureMouse() } else { releaseMouse() }
    }

    private func look(_ e: NSEvent) {
        if skipNextLook { skipNextLook = false; return }
        if game.poolAiming != nil {
            game.poolLook(dx: Float(e.deltaX), dy: Float(e.deltaY))
        } else {
            game.look(dx: Float(e.deltaX), dy: Float(e.deltaY))
        }
    }

    // MARK: Draw-on-demand

    var isRunning: Bool { link.map { !$0.isPaused } ?? false }
    var currentLinkFPS: Int { linkFPS }

    func wake() {
        guard let link, link.isPaused else { return }
        if window?.occlusionState.contains(.visible) == false { return }
        renderer.lastTime = 0
        link.isPaused = false
    }

    func sleep() {
        guard let link, !link.isPaused else { return }
        link.isPaused = true
        if game.fps != 0 { game.fps = 0 }   // honest counter: nothing is being drawn
    }

    @objc private func displayTick(_ l: CADisplayLink) {
        draw()   // → Renderer.draw(in:)
    }

    /// Full frame rate while things move; a gentle 30 fps when only effects animate.
    /// The display link takes the new rate on its next frame; no restart needed.
    func setFrameRate(fast: Bool) {
        let screen = max(30, window?.screen?.maximumFramesPerSecond ?? 60)
        let cap = game.settings.maxFPS == 0 ? screen : min(screen, game.settings.maxFPS)
        let fps = fast ? cap : min(30, cap)
        guard let link, linkFPS != fps else { return }
        linkFPS = fps
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(min(fps, 30)), maximum: Float(fps), preferred: Float(fps))
    }

    private func startHiddenTicks() {
        guard hiddenTimer == nil else { return }
        var last = CACurrentMediaTime()
        let t = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            guard let self else { return }
            let now = CACurrentMediaTime()
            _ = self.game.update(dt: now - last, now: now)
            last = now
        }
        RunLoop.main.add(t, forMode: .common)
        hiddenTimer = t
    }

    private func stopHiddenTicks() {
        hiddenTimer?.invalidate()
        hiddenTimer = nil
    }

    /// Forget held keys: their key-ups may never arrive here.
    private func resetKeys() {
        game.forgetHeldKeys()
        throwingWithMouse = false
        game.laserTrigger = false
    }

    /// Called every game tick: modifiers and mouse buttons have the same missed-release problem
    /// as keys, so ask the system about them too.
    func pollInput() {
        let focused = window?.firstResponder === self && window?.isKeyWindow == true
        let flags = focused ? NSEvent.modifierFlags : []
        game.shiftHeld = flags.contains(.shift)
        game.ctrlHeld = flags.contains(.control)
        if NSEvent.pressedMouseButtons & 1 == 0 {
            if firingWithMouse { firingWithMouse = false; game.laserTrigger = false }
            if throwingWithMouse {
                throwingWithMouse = false
                game.releaseThrow()
            }
            if game.poolAim.charging && game.poolAim.viaMouse { game.poolChargeEnd() }
        }
    }

    func applySettings() {
        setFrameRate(fast: true)   // a new cap applies on the next frame
        updateDrawableSize()
        wake()
    }

    private func updateDrawableSize() {
        // With effects on, the window always gets its full resolution and only the picture behind the
        // name tags is drawn at the chosen scale. With everything off there is no "behind".
        let s0 = game.settings
        let inWindow = FrameScene.usesPost(effects: s0.effects, dof: s0.dofAmount) || s0.renderScale == 0 ? 1 : s0.renderScale
        let scale = (window?.backingScaleFactor ?? 2) * CGFloat(inWindow)
        let s = CGSize(width: max(1, (bounds.width * scale).rounded()), height: max(1, (bounds.height * scale).rounded()))
        if drawableSize != s { drawableSize = s }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateDrawableSize()
        wake()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
        wake()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let o = occlusionObserver { NotificationCenter.default.removeObserver(o) }
        keyObservers.forEach(NotificationCenter.default.removeObserver)
        keyObservers = []
        workspaceObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        workspaceObservers = []
        link?.invalidate()
        link = nil
        linkFPS = 0
        guard let w = window else { releaseMouse(); stopHiddenTicks(); return }
        let l = displayLink(target: self, selector: #selector(displayTick(_:)))
        l.isPaused = true
        l.add(to: .main, forMode: .common)
        link = l
        setFrameRate(fast: true)
        // Never keep the cursor locked when the window or app loses focus (⌘-Tab, sheets, etc.).
        let nc = NotificationCenter.default
        keyObservers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: w, queue: .main) { [weak self] _ in
            self?.releaseMouse()
            self?.resetKeys()
        })
        keyObservers.append(nc.addObserver(forName: NSWindow.didBecomeKeyNotification, object: w, queue: .main) { [weak self] _ in
            self?.resetKeys()
        })
        keyObservers.append(nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.releaseMouse()
            self?.resetKeys()
        })
        occlusionObserver = NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] _ in
            guard let self else { return }
            if w.occlusionState.contains(.visible) {
                self.stopHiddenTicks()
                self.wake()
            } else {
                self.resetKeys()
                self.sleep()
                self.startHiddenTicks()
            }
        }
        // Everything else that can swallow a key-up while we aren't looking: menus (their tracking
        // loop eats events without the window ever losing focus), sleeping, locking the screen.
        keyObservers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            self?.resetKeys()
        })
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification] {
            workspaceObservers.append(ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.releaseMouse()
                self?.resetKeys()
            })
        }
        updateDrawableSize()
        w.makeFirstResponder(self)
        wake()
    }

    func focus(capture: Bool = false) {
        window?.makeFirstResponder(self)
        if capture { updateMouseCapture() }
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func resignFirstResponder() -> Bool {
        resetKeys()
        releaseMouse()   // e.g. Return to chat
        return true
    }

    override func keyDown(with e: NSEvent) {
        let k = e.keyCode
        // ⌘ combinations are shortcuts, never movement. (⌃ is crouch here.)
        if e.modifierFlags.contains(.command) {
            super.keyDown(with: e)
            return
        }
        // A key repeat is not a press: it must never bring back a key we've decided is up.
        if e.isARepeat { return }
        // Behind an open panel nothing else listens to the keys.
        if game.panel != nil {
            if k == Key.esc || k == Key.e { game.panel = nil }
            return
        }
        switch k {
        case Key.w, Key.a, Key.s, Key.d, Key.up, Key.down, Key.left, Key.right:
            game.keyPressed(k)
            return
        default:
            break
        }
        switch k {
        case Key.ret: game.chatFocusRequest += 1
        case Key.space where game.poolAiming != nil:
            game.keyPressed(k)            // so the poll can notice its release too
            game.poolChargeBegin(viaMouse: false)
        case Key.space, Key.three: game.jump()
        case Key.one: game.emote(.wave)
        case Key.two: game.emote(.dance)
        case Key.e: game.useKey()
        case Key.m: game.meow()
        case Key.b: game.editMode.toggle()
        case Key.v: game.firstPerson.toggle()
        case Key.g: game.grabOrDrop()
        case Key.q: game.dropHeld()
        case Key.f, Key.t:
            if game.laserPlaying {
                game.keyPressed(k)
                game.laserTrigger = true
                game.fireLaser()
                return
            }
            if k == Key.f { game.useHeld(); return }
            game.keyPressed(k)            // so the poll can notice its release too
            game.beginThrowCharge()
        case Key.x where game.showingResults: game.skipResults()
        case Key.r where game.editMode: game.rotateSelected()
        case Key.r where game.parkour != nil: game.restartParkour()
        case Key.del where game.editMode, Key.fwdDel where game.editMode: game.deleteSelected()
        case Key.esc:
            game.cancelWalk()
            resetKeys()                   // "pausing" with a key held: its key-up may land elsewhere
            if game.poolAiming != nil { game.closePool() }
            else if mouseCaptured { releaseMouse() } else if game.selectedItemID != nil { game.selectedItemID = nil } else if game.editMode { game.editMode = false }
        default: break   // unmapped keys do nothing (passing them on makes macOS beep)
        }
    }

    override func keyUp(with e: NSEvent) {
        game.keyReleased(e.keyCode)   // the app-wide monitor also catches this; releasing twice is harmless
    }

    // MARK: Mouse / trackpad

    private func ndc(_ e: NSEvent) -> SIMD2<Float> { ndc(windowPoint: e.locationInWindow) }

    private func ndc(windowPoint: NSPoint) -> SIMD2<Float> {
        let p = convert(windowPoint, from: nil)
        return SIMD2(Float(p.x / max(bounds.width, 1)) * 2 - 1, Float(p.y / max(bounds.height, 1)) * 2 - 1)
    }

    override func mouseMoved(with e: NSEvent) {
        if mouseCaptured { look(e) }
    }

    override func mouseDown(with e: NSEvent) {
        // Control-click is the Mac's right click, except in play, where Control is crouch.
        if e.modifierFlags.contains(.control) && game.editMode { rightMouseDown(with: e); return }
        window?.makeFirstResponder(self)
        if mouseCaptured, game.poolAiming != nil {
            game.poolChargeBegin(viaMouse: true)
            downPoint = nil
            return
        }
        if mouseCaptured, game.laserPlaying {
            game.laserTrigger = true          // held down: keeps firing
            firingWithMouse = true
            game.fireLaser()
            game.wake()
            downPoint = nil
            return
        }
        if mouseCaptured {
            if game.swat(ndc: .zero) {
                // a drone was under the crosshair
            } else if game.heldKind != nil {
                // Holding a toy: press to wind up, release to throw (longer press = farther). The launcher fires.
                game.beginThrowCharge()
                throwingWithMouse = true
            } else {
                // Otherwise click acts on whatever is under the crosshair: grab, sit, switch on, walk.
                game.click(ndc: .zero)
            }
            downPoint = nil
            return
        }
        if game.wantsMouseCapture {
            captureMouse()   // first click just grabs the mouse, like most games
            downPoint = nil
            return
        }
        downPoint = e.locationInWindow
        lastDrag = e.locationInWindow
        dragKind = .none
    }

    override func mouseDragged(with e: NSEvent) {
        if mouseCaptured { look(e); return }
        guard let down = downPoint else { return }
        let p = e.locationInWindow
        if case .none = dragKind {
            guard hypot(p.x - down.x, p.y - down.y) > 4 else { return }
            // Pick what was under the cursor when the button went down, not where it is now
            // (a quick flick on a small item would otherwise miss it and orbit instead).
            if let (id, off) = game.beginItemDrag(ndc: ndc(windowPoint: down)) { dragKind = .item(id, off) } else { dragKind = .orbit }
        }
        switch dragKind {
        case .orbit:
            game.orbit(dx: Float(p.x - lastDrag.x), dy: Float(p.y - lastDrag.y) * -1)
        case let .item(id, off):
            game.dragItem(id, offset: off, ndc: ndc(e), snap: !e.modifierFlags.contains(.option))
        case .none:
            break
        }
        lastDrag = p
    }

    override func mouseUp(with e: NSEvent) {
        if game.poolAim.charging && game.poolAim.viaMouse { game.poolChargeEnd() }
        if throwingWithMouse {
            throwingWithMouse = false
            game.releaseThrow()
        }
        guard downPoint != nil else { dragKind = .none; return }
        switch dragKind {
        case .none: game.click(ndc: ndc(e))
        case .item: game.endItemDrag()
        case .orbit: break
        }
        downPoint = nil
        dragKind = .none
    }

    override func rightMouseDown(with e: NSEvent) {
        lastDrag = e.locationInWindow
        if mouseCaptured { game.useHeld() }   // right click = use (squeak, open umbrella, ...)
    }

    override func rightMouseDragged(with e: NSEvent) {
        if mouseCaptured { look(e); return }
        let p = e.locationInWindow
        game.orbit(dx: Float(p.x - lastDrag.x), dy: Float(lastDrag.y - p.y))
        lastDrag = p
    }

    override func scrollWheel(with e: NSEvent) {
        if mouseCaptured && e.hasPreciseScrollingDeltas { return }   // trackpad swipes don't fight mouse look
        if e.hasPreciseScrollingDeltas {
            // Trackpad: two-finger swipe orbits; pinch zooms (magnify below).
            game.orbit(dx: Float(e.scrollingDeltaX) * 1.2, dy: Float(e.scrollingDeltaY) * 1.2)
        } else {
            game.zoom(Float(e.scrollingDeltaY) * 0.05)
        }
    }

    override func magnify(with e: NSEvent) {
        game.zoom(Float(e.magnification) * 1.5)
    }
}

struct GameViewRepresentable: NSViewRepresentable {
    let game: GameState

    func makeNSView(context: Context) -> NSView {
        if let v = GameView(game: game) { return v }
        let t = NSTextField(labelWithString: "Metal isn't available on this Mac.")
        t.alignment = .center
        return t
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
