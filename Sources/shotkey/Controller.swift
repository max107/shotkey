import AppKit
import ScreenCaptureKit

/// Routes a hotkey to a capture and delivers the image.
@MainActor
final class Controller {
    private var selection: Selection?
    private let shutter = NSSound(
        contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif",
        byReference: true)

    func handle(_ action: Action) {
        log("\(action) pressed")
        // a second press while the overlay is up starts over instead of being lost
        selection?.cancel()
        let toClipboard = Output.clipboardByDefault != action.isAlt
        switch action {
        case .screen, .screenAlt:
            Task { await captureScreen(toClipboard: toClipboard) }
        case .area, .areaAlt:
            startSelection(toClipboard: toClipboard)
        }
    }

    /// Cmd+Shift+3: the whole display under the mouse pointer.
    private func captureScreen(toClipboard: Bool) async {
        let started = Date()
        do {
            let content = try await Capture.shareableContent()
            let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
                ?? NSScreen.screens[0]
            guard let display = Capture.display(for: screen, in: content) else {
                throw CaptureError.noDisplay
            }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let image = try await Capture.image(filter: filter, sourceRect: nil)
            deliver(image, scale: CGFloat(filter.pointPixelScale), toClipboard: toClipboard, kind: "screen", started: started)
        } catch {
            log("screen capture failed: \(error)")
        }
    }

    /// Cmd+Shift+4: a dragged area, or a window after Space.
    private func startSelection(toClipboard: Bool) {
        let started = Date()
        // fetched before the overlay is shown, so the overlay is not in the
        // window list; the capture starts after the overlay is gone anyway
        let content = Task { try await Capture.shareableContent() }
        let selection = Selection { [weak self] result in
            guard let self else { return }
            self.selection = nil
            guard let result else { return }
            Task { @MainActor in
                do {
                    // let the app that got the focus back redraw its windows as active
                    try await Task.sleep(for: .milliseconds(100))
                    let (filter, rect, kind) = try Self.filter(for: result, in: try await content.value)
                    let image = try await Capture.image(filter: filter, sourceRect: rect)
                    self.deliver(image, scale: CGFloat(filter.pointPixelScale), toClipboard: toClipboard, kind: kind, started: started)
                } catch {
                    log("selection capture failed: \(error)")
                }
            }
        }
        self.selection = selection
        selection.begin()
        log("selection overlay up, \(Int(Date().timeIntervalSince(started) * 1000)) ms after the hotkey")
    }

    private static func filter(for result: Selection.Result, in content: SCShareableContent) throws
        -> (SCContentFilter, CGRect?, String)
    {
        switch result {
        case let .area(screen, rect):
            guard let display = Capture.display(for: screen, in: content) else { throw CaptureError.noDisplay }
            // ScreenCaptureKit wants the rect in display points, origin top left
            let source = CGRect(
                x: rect.minX - screen.frame.minX,
                y: screen.frame.maxY - rect.maxY,
                width: rect.width, height: rect.height)
            return (SCContentFilter(display: display, excludingWindows: []), source, "area")
        case let .window(id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw CaptureError.noWindow(id)
            }
            return (SCContentFilter(desktopIndependentWindow: window), nil, "window")
        }
    }

    private func deliver(_ image: CGImage, scale: CGFloat, toClipboard: Bool, kind: String, started: Date) {
        do {
            let target = try Output.deliver(image, scale: scale, toClipboard: toClipboard)
            if Output.uiSoundsEnabled { shutter?.play() }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            log("\(kind) \(image.width)x\(image.height) → \(target), \(ms) ms after the hotkey")
        } catch {
            log("saving the \(kind) shot failed: \(error)")
        }
    }
}

enum CaptureError: Error {
    case noDisplay
    case noWindow(CGWindowID)
    case encoding
}

enum Capture {
    static func shareableContent() async throws -> SCShareableContent {
        try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
    }

    static func display(for screen: NSScreen, in content: SCShareableContent) -> SCDisplay? {
        let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        return content.displays.first { $0.displayID == id }
    }

    /// One frame of the filter's content, or of `sourceRect` inside it, at
    /// full pixel resolution and without the mouse pointer.
    static func image(filter: SCContentFilter, sourceRect: CGRect?) async throws -> CGImage {
        let config = SCStreamConfiguration()
        let scale = CGFloat(filter.pointPixelScale)
        let size = sourceRect?.size ?? filter.contentRect.size
        if let sourceRect { config.sourceRect = sourceRect }
        config.width = Int((size.width * scale).rounded())
        config.height = Int((size.height * scale).rounded())
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = false  // window shots keep the shadow, as in macOS
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }
}

/// Clipboard or file, following the system screenshot settings
/// (`defaults read com.apple.screencapture`).
enum Output {
    private static var prefs: UserDefaults? { UserDefaults(suiteName: "com.apple.screencapture") }

    static var clipboardByDefault: Bool {
        let target = prefs?.string(forKey: "target-screenshot") ?? prefs?.string(forKey: "target")
        return target == "clipboard"
    }

    /// "Play user interface sound effects" in Sound settings.
    static var uiSoundsEnabled: Bool {
        (UserDefaults.standard.object(forKey: "com.apple.sound.uiaudio.enabled") as? Int ?? 1) != 0
    }

    /// Returns where the image went, for the log.
    static func deliver(_ image: CGImage, scale: CGFloat, toClipboard: Bool) throws -> String {
        let rep = NSBitmapImageRep(cgImage: image)
        // point size, so the PNG carries the Retina DPI and pastes at its real size
        rep.size = NSSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        guard let png = rep.representation(using: .png, properties: [:]) else { throw CaptureError.encoding }

        if toClipboard {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setData(png, forType: .png)
            return "clipboard"
        }
        let url = fileURL()
        try png.write(to: url, options: .withoutOverwriting)
        return url.path
    }

    private static func fileURL() -> URL {
        let dir = prefs?.string(forKey: "location").map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Screenshot \(formatter.string(from: Date()))"
        var url = dir.appendingPathComponent("\(base).png")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent("\(base) (\(n)).png")
            n += 1
        }
        return url
    }
}
