import AppKit
import KVMCore
import SwiftUI

/// Hosts the video layer and turns local events into remote input.
final class ConsoleNSView: NSView {
    private let session: Session
    private let settings: AppSettings
    private var videoSize = CGSize.zero
    private var monitor: Any?
    private var tap: SystemKeyTap?
    private var scroll = CGPoint.zero
    private var pointerHidden = false
    private var relativeRemainder = CGPoint.zero

    init(session: Session, settings: AppSettings) {
        self.session = session
        self.settings = settings
        super.init(frame: .zero)
        layer = CALayer()
        layer?.backgroundColor = .black
        wantsLayer = true
        layer?.addSublayer(session.renderer.layer)
        session.renderer.onSizeChange = { [weak self] size in
            Task { @MainActor in
                self?.videoSize = size
                self?.needsLayout = true
            }
        }
        // Full-rate pointer events; MousePacer decides what to send.
        NSEvent.isMouseCoalescingEnabled = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: Layout

    override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        let video = session.renderer.layer
        var rect = bounds
        if videoSize.width > 0, bounds.width > 0, bounds.height > 0 {
            let fit = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
            let size = CGSize(width: videoSize.width * fit, height: videoSize.height * fit)
            rect = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                          width: size.width, height: size.height)
        }
        rect = backingAlignedRect(rect, options: .alignAllEdgesNearest)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.contentsScale = scale
        video.frame = rect
        video.drawableSize = CGSize(width: max(1, rect.width * scale), height: max(1, rect.height * scale))
        CATransaction.commit()
        session.renderer.redraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return release() }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(lostFocus), name: name, object: window)
        }
        window.acceptsMouseMovedEvents = true
        window.makeFirstResponder(self)
        capture()
    }

    // MARK: Capture

    @objc private func lostFocus() { release() }

    func capture() {
        guard monitor == nil, let window, window.isKeyWindow else { return }
        // A monitor sees key-up events that AppKit withholds while Command is down.
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, event.window === self.window || event.window == nil else { return event }
            return self.handleKey(event) ? nil : event
        }
        if settings.captureSystemKeys {
            tap = SystemKeyTap { [weak self] event in self?.handleKey(event) ?? false }
        }
        settings.isCaptured = true
        updatePointer()
    }

    func release() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        tap = nil
        session.control?.releaseAll()
        settings.isCaptured = false
        updatePointer()
    }

    private func handleKey(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.control, .option, .command, .shift])
        if event.type == .keyDown, event.keyCode == 53, modifiers == [.control, .option] {
            release()
            return true
        }
        guard let control = session.control, var code = KeyMap.code(for: event.keyCode) else { return true }
        if settings.swapCommandControl { code = KeyMap.swappingCommandAndControl(code) }
        switch event.type {
        case .keyDown:
            if !event.isARepeat { control.key(code, down: true) }
        case .keyUp:
            control.key(code, down: false)
        case .flagsChanged:
            if code == "CapsLock" {
                control.chord([code])
            } else if let mask = KeyMap.modifierMask(for: event.keyCode) {
                control.key(code, down: event.modifierFlags.rawValue & mask != 0)
            }
        default: break
        }
        return true
    }

    // MARK: Pointer

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    private var isRelative: Bool { !session.device.absoluteMouse }

    /// Hides the Mac pointer when asked to, and locks it in place for relative mice.
    func updatePointer() {
        let lock = settings.isCaptured && isRelative
        CGAssociateMouseAndMouseCursorPosition(lock ? 0 : 1)
        let inside = window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) }.map(bounds.contains) ?? false
        let hide = settings.isCaptured && (lock || (settings.hidePointer && inside))
        if hide != pointerHidden {
            pointerHidden = hide
            if hide { NSCursor.hide() } else { NSCursor.unhide() }
        }
    }

    override func mouseEntered(with event: NSEvent) { updatePointer() }
    override func mouseExited(with event: NSEvent) { updatePointer() }

    private func moved(_ event: NSEvent) {
        guard settings.isCaptured, !session.isMeasuring, let control = session.control else { return }
        if isRelative {
            // Carry fractions so slow movement is not lost.
            relativeRemainder.x += event.deltaX
            relativeRemainder.y += event.deltaY
            let (dx, dy) = (relativeRemainder.x.rounded(.towardZero), relativeRemainder.y.rounded(.towardZero))
            relativeRemainder.x -= dx
            relativeRemainder.y -= dy
            if dx != 0 || dy != 0 { control.moveBy(dx: Int(dx), dy: Int(dy)) }
        } else {
            let p = convert(event.locationInWindow, from: nil)
            let rect = session.renderer.layer.frame
            guard rect.width > 0, rect.height > 0 else { return }
            control.move(x: (p.x - rect.minX) / rect.width, y: (rect.maxY - p.y) / rect.height)
        }
    }

    private func click(_ event: NSEvent, down: Bool) {
        if down && !settings.isCaptured {
            window?.makeFirstResponder(self)
            capture()
            return
        }
        guard settings.isCaptured, !(down && session.isMeasuring) else { return }
        moved(event)
        let button: MouseButton? = switch event.buttonNumber {
        case 0: .left
        case 1: .right
        case 2: .middle
        case 3: .up
        case 4: .down
        default: nil
        }
        if let button { session.control?.button(button, down: down) }
    }

    override func mouseMoved(with event: NSEvent) { moved(event) }
    override func mouseDragged(with event: NSEvent) { moved(event) }
    override func rightMouseDragged(with event: NSEvent) { moved(event) }
    override func otherMouseDragged(with event: NSEvent) { moved(event) }
    override func mouseDown(with event: NSEvent) { click(event, down: true) }
    override func mouseUp(with event: NSEvent) { click(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { click(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { click(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { click(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { click(event, down: false) }

    override func scrollWheel(with event: NSEvent) {
        guard settings.isCaptured else { return }
        // Trackpads report points, wheels report lines. HID wants whole wheel steps.
        let step = event.hasPreciseScrollingDeltas ? 12.0 : 1.0
        scroll.x += event.scrollingDeltaX / step
        scroll.y += event.scrollingDeltaY / step
        let (dx, dy) = (scroll.x.rounded(.towardZero), scroll.y.rounded(.towardZero))
        scroll.x -= dx
        scroll.y -= dy
        if dx != 0 || dy != 0 { session.control?.wheel(dx: Int(dx), dy: Int(dy)) }
    }
}

/// Catches shortcuts macOS would act on itself (Command-Tab, Command-Space). Needs Accessibility
/// permission, and exists only while the console has the keyboard.
@MainActor
final class SystemKeyTap {
    private let handler: (NSEvent) -> Bool
    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    init?(_ handler: @escaping (NSEvent) -> Bool) {
        self.handler = handler
        guard AXIsProcessTrusted() else { return nil }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | 1 << $1.rawValue }
        port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, info in
                let keep = MainActor.assumeIsolated {
                    let tap = Unmanaged<SystemKeyTap>.fromOpaque(info!).takeUnretainedValue()
                    return tap.receive(type, event)
                }
                return keep ? Unmanaged.passUnretained(event) : nil
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let port else { return nil }
        source = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }

    isolated deinit {
        if let port { CFMachPortInvalidate(port) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
    }

    /// Returns whether macOS should still see the event.
    private func receive(_ type: CGEventType, _ event: CGEvent) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port { CGEvent.tapEnable(tap: port, enable: true) }
            return true
        }
        guard let key = NSEvent(cgEvent: event) else { return true }
        return !handler(key)
    }
}

struct ConsoleView: NSViewRepresentable {
    let session: Session
    let settings: AppSettings
    // Read here so SwiftUI calls updateNSView when they change.
    let absoluteMouse: Bool
    let hidePointer: Bool

    func makeNSView(context: Context) -> ConsoleNSView { ConsoleNSView(session: session, settings: settings) }
    func updateNSView(_ view: ConsoleNSView, context: Context) { view.updatePointer() }
    static func dismantleNSView(_ view: ConsoleNSView, coordinator: ()) { view.release() }
}
