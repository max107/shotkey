import AppKit
import ScreenCaptureKit

/// Routes a hotkey to a capture and delivers the image, or to a recording.
@MainActor
final class Controller {
    private var selection: Selection?
    /// The running recording, until its file is final or it failed.
    private var recording: Recording?
    /// Between the end of the selection and the stream running.
    private var recordingStarting = false
    private let shutter = NSSound(
        contentsOfFile: "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Screen Capture.aif",
        byReference: true)

    func handle(_ action: Action) {
        log("\(action) pressed")
        if action == .record {
            handleRecord()
            return
        }
        // a second press while the overlay is up starts over instead of being lost
        selection?.cancel()
        startSelection(toClipboard: Output.clipboardByDefault != action.isAlt)
    }

    /// Cmd+Shift+3: stops the running recording, else picks what to record.
    /// Screenshots are not affected by a recording.
    private func handleRecord() {
        if let recording {
            recording.stop()  // ignored while the file is being finalized
            return
        }
        if recordingStarting {
            log("recording is starting, ignored")
            return
        }
        // a second press while an overlay is up starts over instead of being lost
        selection?.cancel()
        startRecordingSelection()
    }

    /// Cmd+Shift+3: a dragged area, a window after Space, or a click for the
    /// whole screen.
    private func startRecordingSelection() {
        let selection = Selection(purpose: .recording) { [weak self] result in
            guard let self else { return }
            self.selection = nil
            guard let result else { return }
            self.recordingStarting = true
            Task { @MainActor in
                defer { self.recordingStarting = false }
                do {
                    // fetched after the overlay: a fresh list finds the window,
                    // and the delay does not matter for a recording
                    let content = try await Capture.shareableContent()
                    let (filter, rect, kind) = try Self.filter(for: result, in: content)
                    let recording = try await Recording.start(
                        filter: filter, sourceRect: rect, kind: kind, frame: Self.frame(of: result, in: content)
                    ) { [self] ended in
                        if self.recording === ended { self.recording = nil }
                    }
                    // it may have ended already, before this line
                    if !recording.hasEnded { self.recording = recording }
                } catch {
                    log("recording failed: \(error)")
                }
            }
        }
        self.selection = selection
        selection.begin()
        log("recording selection overlay up")
    }

    /// Where the red frame goes, in global Cocoa coordinates: the area, or the
    /// window where it is when the recording starts. None for a whole screen.
    private static func frame(of result: Selection.Result, in content: SCShareableContent) -> CGRect? {
        switch result {
        case let .area(_, rect):
            return rect
        case .screen:
            return nil
        case let .window(id):
            // SCWindow.frame has its origin at the top left of the primary display
            guard let window = content.windows.first(where: { $0.windowID == id }) else { return nil }
            let primaryHeight = NSScreen.screens[0].frame.height
            let f = window.frame
            return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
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

    /// The red dot of a recording is not excluded: the menu bar with every
    /// status item is one WindowServer window, so it shows whenever the
    /// recorded area covers the menu bar.
    private static func filter(for result: Selection.Result, in content: SCShareableContent)
        throws -> (SCContentFilter, CGRect?, String)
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
        case let .screen(screen):
            guard let display = Capture.display(for: screen, in: content) else { throw CaptureError.noDisplay }
            return (SCContentFilter(display: display, excludingWindows: []), nil, "screen")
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
