import AppKit
import CoreGraphics

/// The Cmd+Shift+4 and Cmd+Shift+3 overlay: drag an area, or press Space and
/// click a window. Esc cancels. For a recording a click without a drag takes
/// the whole screen instead of cancelling.
///
/// One transparent panel per screen. The panels are non-activating: they
/// become key without activating shotkey, so the active app keeps the focus
/// and the menu bar, and its windows are captured as they look. Esc and
/// Space reach the key panel. The crosshair needs BackgroundCursor: the
/// window server ignores cursor changes from an inactive app.
@MainActor
final class Selection {
    enum Result {
        case area(NSScreen, CGRect)  // global Cocoa coordinates
        case window(CGWindowID)
        case screen(NSScreen)  // recording only: a click without a drag
    }

    enum Mode { case area, window }

    /// What the selection is for. Only the click without a drag differs.
    enum Purpose { case screenshot, recording }

    private(set) var mode = Mode.area
    private(set) var dragStart: NSPoint?
    private(set) var dragScreen: NSScreen?
    private(set) var dragCurrent: NSPoint?
    private(set) var hovered: (id: CGWindowID, frame: CGRect)?  // frame in global Cocoa coordinates

    private var panels: [OverlayPanel] = []
    private let purpose: Purpose
    private let finish: (Result?) -> Void

    init(purpose: Purpose = .screenshot, finish: @escaping (Result?) -> Void) {
        self.purpose = purpose
        self.finish = finish
    }

    func begin() {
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
        // shotkey stays inactive, and the window server ignores cursor
        // changes from a background app unless its connection allows them
        BackgroundCursor.allow()
        NSCursor.crosshair.set()
        // the window server puts back the cursor of the app under the pointer
        // once the panels are on screen; set it again after that
        for delay in [0.0, 0.05, 0.15] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.panels.isEmpty else { return }
                NSCursor.crosshair.set()
            }
        }
        // the terminal hides the pointer while typing and only shows it on
        // mouse moves; unhide it so the crosshair is there from the start
        CGDisplayShowCursor(CGMainDisplayID())
    }

    func cancel() { end(nil) }

    // MARK: events from the panels (global Cocoa coordinates)

    func mouseMoved(to point: NSPoint) {
        NSCursor.crosshair.set()
        if mode == .window { updateHovered(at: point) }
        redraw()  // the window highlight follows the pointer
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
        // a recording takes the whole screen on a click without a drag at all
        // (a thin strip is still a miss)
        if purpose == .recording, let start = dragStart, abs(point.x - start.x) < 3, abs(point.y - start.y) < 3,
            let screen = dragScreen ?? NSScreen.screens.first(where: { NSMouseInRect(point, $0.frame, false) })
        {
            log("selection: click without a drag, whole screen")
            end(.screen(screen))
            return
        }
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
        NSCursor.arrow.set()  // the active app sets its own cursor on the next move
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

/// Lets this inactive app set the cursor. The window server gives the cursor
/// to the foreground app and drops NSCursor.set() from any other one; the
/// private connection property "SetsCursorInBackground" lifts that for this
/// process. It is set once and stays for the life of the connection.
@MainActor
enum BackgroundCursor {
    private static var allowed = false

    static func allow() {
        guard !allowed else { return }
        let cid = CGSDefaultConnection()
        let err = CGSSetConnectionProperty(cid, cid, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
        if err == 0 {
            allowed = true
        } else {
            log("cursor: SetsCursorInBackground failed (\(err)), the crosshair may not show")
        }
    }
}

// private SkyLight calls, re-exported by CoreGraphics
@_silgen_name("_CGSDefaultConnection")
private func CGSDefaultConnection() -> Int32

@_silgen_name("CGSSetConnectionProperty")
private func CGSSetConnectionProperty(_ cid: Int32, _ target: Int32, _ key: CFString, _ value: CFTypeRef) -> Int32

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
                rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                owner: self))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func global(_ event: NSEvent) -> NSPoint {
        window?.convertPoint(toScreen: event.locationInWindow) ?? NSEvent.mouseLocation
    }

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
                if let rect = selection.dragRect {
                    let local = rect.offsetBy(dx: -origin.x, dy: -origin.y)
                    if local.intersects(bounds) {
                        NSColor(white: 0.6, alpha: 0.25).setFill()
                        local.fill()
                        NSColor(white: 1, alpha: 0.9).setStroke()
                        let border = NSBezierPath(rect: local.insetBy(dx: 0.5, dy: 0.5))
                        border.lineWidth = 1
                        border.stroke()
                        drawSize(of: rect, near: selection.dragCurrent.map { NSPoint(x: $0.x - origin.x, y: $0.y - origin.y) })
                    }
                }
            case .window:
                if let hovered = selection.hovered {
                    let local = hovered.frame.offsetBy(dx: -origin.x, dy: -origin.y)
                    if local.intersects(bounds) {
                        NSColor.systemBlue.withAlphaComponent(0.25).setFill()
                        local.fill()
                    }
                }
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
