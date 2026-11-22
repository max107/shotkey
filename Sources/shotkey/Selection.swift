import AppKit

/// The Cmd+Shift+4 overlay: drag an area, or press Space and click a window.
/// Esc cancels.
///
/// One transparent panel per screen. shotkey activates itself while the
/// overlay is up: an inactive app can neither set the crosshair cursor nor
/// rely on getting Esc and Space. The app that was active before gets the
/// focus back before the capture, so its windows are captured as they look.
@MainActor
final class Selection {
    enum Result {
        case area(NSScreen, CGRect)  // global Cocoa coordinates
        case window(CGWindowID)
    }

    enum Mode { case area, window }

    private(set) var mode = Mode.area
    private(set) var dragStart: NSPoint?
    private(set) var dragScreen: NSScreen?
    private(set) var dragCurrent: NSPoint?
    private(set) var hovered: (id: CGWindowID, frame: CGRect)?  // frame in global Cocoa coordinates

    private var panels: [OverlayPanel] = []
    private var previousApp: NSRunningApplication?
    private let finish: (Result?) -> Void

    init(finish: @escaping (Result?) -> Void) {
        self.finish = finish
    }

    func begin() {
        previousApp = NSWorkspace.shared.frontmostApplication
        let mouse = NSEvent.mouseLocation
        for screen in NSScreen.screens {
            let panel = OverlayPanel(screen: screen, selection: self)
            panels.append(panel)
            if NSMouseInRect(mouse, screen.frame, false) {
                panel.makeKeyAndOrderFront(nil)
            } else {
                panel.orderFrontRegardless()
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        NSCursor.crosshair.set()
    }

    func cancel() { end(nil) }

    // MARK: events from the panels (global Cocoa coordinates)

    func mouseMoved(to point: NSPoint) {
        NSCursor.crosshair.set()
        if mode == .window { updateHovered(at: point) }
    }

    func mouseDown(at point: NSPoint) {
        switch mode {
        case .area:
            dragStart = point
            dragCurrent = point
            dragScreen = NSScreen.screens.first { NSMouseInRect(point, $0.frame, false) }
        case .window:
            updateHovered(at: point)
            if let hovered { end(.window(hovered.id)) }
        }
    }

    func mouseDragged(to point: NSPoint) {
        guard mode == .area, dragStart != nil else { return }
        dragCurrent = point
        redraw()
    }

    func mouseUp(at point: NSPoint) {
        guard mode == .area, dragStart != nil else { return }
        dragCurrent = point
        // a click without a real drag takes nothing
        guard let start = dragStart, abs(point.x - start.x) >= 3, abs(point.y - start.y) >= 3,
            let screen = dragScreen, let rect = dragRect
        else {
            log("selection: click without a drag, cancelled")
            end(nil)
            return
        }
        end(.area(screen, rect))
    }

    func keyDown(_ keyCode: UInt16) {
        switch Int(keyCode) {
        case 53:  // Esc
            log("selection: Esc, cancelled")
            end(nil)
        case 49:  // Space: area ⇄ window, only before a drag
            guard dragStart == nil else { return }
            mode = mode == .area ? .window : .area
            hovered = nil
            if mode == .window { updateHovered(at: NSEvent.mouseLocation) }
            redraw()
        default:
            break
        }
    }

    /// The dragged rectangle, kept inside the screen where the drag began.
    var dragRect: CGRect? {
        guard let start = dragStart, let current = dragCurrent, let screen = dragScreen else { return nil }
        let rect = CGRect(
            x: min(start.x, current.x), y: min(start.y, current.y),
            width: abs(current.x - start.x), height: abs(current.y - start.y))
        return rect.intersection(screen.frame).integral
    }

    // MARK: private

    private func end(_ result: Result?) {
        guard !panels.isEmpty else { return }  // already ended
        for panel in panels { panel.orderOut(nil) }
        panels.removeAll()
        NSCursor.arrow.set()
        previousApp?.activate()
        finish(result)
    }

    private func redraw() {
        for panel in panels { panel.contentView?.needsDisplay = true }
    }

    /// The frontmost normal window under the point. CGWindowList returns
    /// windows front to back, in global coordinates with the origin at the
    /// top left of the primary display.
    private func updateHovered(at point: NSPoint) {
        let primaryHeight = NSScreen.screens[0].frame.height
        let cgPoint = CGPoint(x: point.x, y: primaryHeight - point.y)
        let me = ProcessInfo.processInfo.processIdentifier
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []

        var found: (CGWindowID, CGRect)?
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                (info[kCGWindowOwnerPID as String] as? pid_t) != me,
                (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                bounds.contains(cgPoint)
            else { continue }
            let frame = CGRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
            found = (id, frame)
            break
        }

        if found?.0 != hovered?.id {
            hovered = found.map { (id: $0.0, frame: $0.1) }
            redraw()
        }
    }
}

/// A borderless panel over one screen, above everything, in every Space.
final class OverlayPanel: NSPanel {
    init(screen: NSScreen, selection: Selection) {
        super.init(
            contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        sharingType = .none  // keep the overlay out of captures
        setFrame(screen.frame, display: false)
        let view = OverlayView(frame: NSRect(origin: .zero, size: screen.frame.size), selection: selection)
        contentView = view
        initialFirstResponder = view
    }

    override var canBecomeKey: Bool { true }
}

final class OverlayView: NSView {
    private unowned let selection: Selection

    init(frame: NSRect, selection: Selection) {
        self.selection = selection
        super.init(frame: frame)
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect],
                owner: self))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func global(_ event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { MainActor.assumeIsolated { selection.mouseMoved(to: global(event)) } }
    override func mouseDown(with event: NSEvent) { MainActor.assumeIsolated { selection.mouseDown(at: global(event)) } }
    override func mouseDragged(with event: NSEvent) { MainActor.assumeIsolated { selection.mouseDragged(to: global(event)) } }
    override func mouseUp(with event: NSEvent) { MainActor.assumeIsolated { selection.mouseUp(at: global(event)) } }
    override func keyDown(with event: NSEvent) { MainActor.assumeIsolated { selection.keyDown(event.keyCode) } }
    override func rightMouseDown(with event: NSEvent) { MainActor.assumeIsolated { selection.cancel() } }

    override func draw(_ dirtyRect: NSRect) {
        // an almost invisible fill: a fully clear window lets clicks through
        NSColor(white: 0, alpha: 0.004).setFill()
        bounds.fill()

        MainActor.assumeIsolated {
            guard let origin = window?.frame.origin else { return }
            switch selection.mode {
            case .area:
                guard let rect = selection.dragRect else { return }
                let local = rect.offsetBy(dx: -origin.x, dy: -origin.y)
                guard local.intersects(bounds) else { return }
                NSColor(white: 0.6, alpha: 0.25).setFill()
                local.fill()
                NSColor(white: 1, alpha: 0.9).setStroke()
                let border = NSBezierPath(rect: local.insetBy(dx: 0.5, dy: 0.5))
                border.lineWidth = 1
                border.stroke()
                drawSize(of: rect, near: selection.dragCurrent.map { NSPoint(x: $0.x - origin.x, y: $0.y - origin.y) })
            case .window:
                guard let hovered = selection.hovered else { return }
                let local = hovered.frame.offsetBy(dx: -origin.x, dy: -origin.y)
                guard local.intersects(bounds) else { return }
                NSColor.systemBlue.withAlphaComponent(0.25).setFill()
                local.fill()
            }
        }
    }

    /// Pixel size of the selection next to the pointer.
    private func drawSize(of rect: CGRect, near point: NSPoint?) {
        guard let point else { return }
        let scale = window?.backingScaleFactor ?? 2
        let text = "\(Int(rect.width * scale)) × \(Int(rect.height * scale))" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = text.size(withAttributes: attrs)
        var box = NSRect(x: point.x + 12, y: point.y - size.height - 12, width: size.width + 8, height: size.height + 4)
        if box.maxX > bounds.maxX { box.origin.x = point.x - box.width - 12 }
        if box.minY < bounds.minY { box.origin.y = point.y + 12 }
        NSColor(white: 0, alpha: 0.6).setFill()
        NSBezierPath(roundedRect: box, xRadius: 3, yRadius: 3).fill()
        text.draw(at: NSPoint(x: box.minX + 4, y: box.minY + 2), withAttributes: attrs)
    }
}
