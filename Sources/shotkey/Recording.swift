import AVFoundation
import AppKit
import ScreenCaptureKit

/// One screen recording: an SCStream that writes a silent H.264 `.mov` through
/// SCRecordingOutput, a red dot in the menu bar while it runs, and the file
/// link on the clipboard once the file is complete.
///
/// ScreenCaptureKit calls the delegates on its own queues; they only hop to
/// the main actor, where all the state lives.
@MainActor
final class Recording: NSObject {
    /// How long to wait for ScreenCaptureKit to finalize the file after a stop
    /// before giving up, so a lost callback cannot block the next recording.
    private static let finalizeTimeout: Duration = .seconds(10)
    /// Recordings older than this are deleted when a new one starts.
    private static let keepFor: TimeInterval = 7 * 24 * 3600

    private let stream: SCStream
    private let output: SCRecordingOutput
    private var events: RecordingEvents?
    private let url: URL
    private let pixelSize: (width: Int, height: Int)
    private let started = Date()
    private var stoppedAt: Date?
    private var statusItem: NSStatusItem?
    private var framePanel: RecordingFrame?
    private var watchdog: Task<Void, Never>?
    private var onEnd: ((Recording) -> Void)?

    /// Stop requested, or the stream died: the file is being finalized.
    private(set) var isStopping = false
    /// Everything is over: the indicator is gone and the controller is told.
    private(set) var hasEnded = false

    private init(
        stream: SCStream, output: SCRecordingOutput, events: RecordingEvents, url: URL,
        pixelSize: (width: Int, height: Int), onEnd: @escaping (Recording) -> Void
    ) {
        self.stream = stream
        self.output = output
        self.events = events
        self.url = url
        self.pixelSize = pixelSize
        self.onEnd = onEnd
    }

    /// Starts recording the filter's content, or `sourceRect` inside it
    /// (display points, origin top left), and shows the red dot and, around
    /// `frame` (global Cocoa coordinates), a red frame. `onEnd` runs once,
    /// when the recording is over for whatever reason.
    static func start(
        filter: SCContentFilter, sourceRect: CGRect?, kind: String, frame: CGRect?,
        onEnd: @escaping (Recording) -> Void
    ) async throws -> Recording {
        let directory = try recordingsDirectory()
        removeOldRecordings(in: directory)
        let url = fileURL(in: directory)

        let scale = CGFloat(filter.pointPixelScale)
        let size = sourceRect?.size ?? filter.contentRect.size
        let width = evenPixels(size.width * scale)
        let height = evenPixels(size.height * scale)

        let config = SCStreamConfiguration()
        if let sourceRect { config.sourceRect = sourceRect }
        config.width = width
        config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.capturesAudio = false
        config.captureMicrophone = false
        config.captureResolution = .best

        let recordingConfig = SCRecordingOutputConfiguration()
        recordingConfig.outputURL = url
        recordingConfig.outputFileType = .mov
        recordingConfig.videoCodecType = .h264

        // the delegates are built before the recording, which does not exist
        // yet, so they reach it through a box filled in below
        let box = RecordingBox()
        let events = RecordingEvents(
            finished: { Task { @MainActor in box.recording?.outputFinished() } },
            outputFailed: { error in Task { @MainActor in box.recording?.outputFailed(error) } },
            streamStopped: { error in Task { @MainActor in box.recording?.streamStopped(error) } })

        let stream = SCStream(filter: filter, configuration: config, delegate: events)
        let output = SCRecordingOutput(configuration: recordingConfig, delegate: events)
        try stream.addRecordingOutput(output)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            stream.startCapture { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }

        let recording = Recording(
            stream: stream, output: output, events: events, url: url, pixelSize: (width, height), onEnd: onEnd)
        box.recording = recording
        recording.showIndicator()
        if let frame { recording.framePanel = RecordingFrame(around: frame) }
        log("recording started (\(kind), \(width)x\(height))")
        return recording
    }

    /// Stops the recording; the file link goes to the clipboard once the file
    /// is complete. A second stop while that is going on is ignored.
    func stop() {
        guard !hasEnded, !isStopping else {
            log("recording: already stopping, ignored")
            return
        }
        beginStopping()
        // on an error the delegates may still report; the watchdog covers the rest
        stream.stopCapture { error in
            if let error { log("recording failed: stopCapture: \(error)") }
        }
    }

    // MARK: events from ScreenCaptureKit (already on the main actor)

    /// The file is complete.
    fileprivate func outputFinished() {
        guard !hasEnded else { return }
        beginStopping()
        let seconds = (stoppedAt ?? Date()).timeIntervalSince(started)
        guard FileManager.default.fileExists(atPath: url.path) else {
            log("recording failed: the finished file \(url.path) is missing")
            end()
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        if pasteboard.writeObjects([url as NSURL]) {
            log(
                "recording \(pixelSize.width)x\(pixelSize.height), \(String(format: "%.1f", seconds)) s → clipboard \(url.path)"
            )
        } else {
            log("recording failed: the clipboard refused the file link \(url.path)")
        }
        end()
    }

    /// The file could not be written.
    fileprivate func outputFailed(_ error: any Error) {
        guard !hasEnded else { return }
        log("recording failed: \(error)")
        end()
    }

    /// The stream died on its own, e.g. the recorded window was closed. The
    /// output may still finalize the file, so wait for it.
    fileprivate func streamStopped(_ error: any Error) {
        guard !hasEnded else { return }
        log("recording failed: \(error)")
        beginStopping()
    }

    // MARK: private

    /// Takes the dot away and starts the countdown for the file. Safe to call
    /// more than once.
    private func beginStopping() {
        guard !isStopping else { return }
        isStopping = true
        stoppedAt = Date()
        removeIndicator()
        watchdog = Task { [weak self] in
            try? await Task.sleep(for: Self.finalizeTimeout)
            guard !Task.isCancelled, let self, !self.hasEnded else { return }
            log("recording failed: the file was not finalized in time")
            self.end()
        }
    }

    private func end() {
        guard !hasEnded else { return }
        hasEnded = true
        watchdog?.cancel()
        watchdog = nil
        removeIndicator()
        events = nil
        let callback = onEnd
        onEnd = nil
        callback?(self)
    }

    // MARK: indicator

    private func showIndicator() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            // palette colours keep the dot red, a plain symbol would follow the menu bar tint
            let symbol = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "shotkey recording")
            button.image = symbol?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
            button.toolTip = "shotkey: остановить запись"
            button.target = self
            button.action = #selector(indicatorClicked)
        }
        statusItem = item
    }

    /// Takes away the red dot and the red frame.
    private func removeIndicator() {
        framePanel?.orderOut(nil)
        framePanel = nil
        guard let item = statusItem else { return }
        NSStatusBar.system.removeStatusItem(item)
        statusItem = nil
    }

    @objc private func indicatorClicked() {
        log("recording: stop clicked in the menu bar")
        stop()
    }

    // MARK: files

    /// H.264 needs even dimensions.
    private static func evenPixels(_ value: CGFloat) -> Int {
        max(2, Int((value / 2).rounded()) * 2)
    }

    private static func recordingsDirectory() throws -> URL {
        let caches = try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let directory = caches.appendingPathComponent("shotkey/recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// The pasted link points at the file, so it has to stay for a while:
    /// only recordings past `keepFor` go.
    private static func removeOldRecordings(in directory: URL) {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
        } catch {
            log("recordings cleanup: listing failed: \(error)")
            return
        }
        let limit = Date().addingTimeInterval(-keepFor)
        for file in files where file.pathExtension.lowercased() == "mov" {
            guard let modified = try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                modified < limit
            else { continue }
            do {
                try FileManager.default.removeItem(at: file)
                log("recordings cleanup: removed \(file.lastPathComponent)")
            } catch {
                log("recordings cleanup: removing \(file.lastPathComponent) failed: \(error)")
            }
        }
    }

    private static func fileURL(in directory: URL) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Screen Recording \(formatter.string(from: Date()))"
        var url = directory.appendingPathComponent("\(base).mov")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent("\(base) (\(n)).mov")
            n += 1
        }
        return url
    }
}

/// A red ring just outside the recorded area. It lies wholly outside the
/// captured rectangle, so it never shows on the video even without
/// `sharingType = .none`, and clicks go through it.
private final class RecordingFrame: NSPanel {
    static let width: CGFloat = 2

    init(around rect: CGRect) {
        let outer = rect.insetBy(dx: -Self.width, dy: -Self.width)
        super.init(contentRect: outer, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        sharingType = .none
        setFrame(outer, display: false)
        contentView = RingView(frame: NSRect(origin: .zero, size: outer.size))
        orderFrontRegardless()
    }

    private final class RingView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            let ring = NSBezierPath(rect: bounds)
            ring.append(NSBezierPath(rect: bounds.insetBy(dx: RecordingFrame.width, dy: RecordingFrame.width)))
            ring.windingRule = .evenOdd
            NSColor.systemRed.setFill()
            ring.fill()
        }
    }
}

/// Lets the delegates, built before the `Recording`, reach it afterwards.
@MainActor
private final class RecordingBox {
    weak var recording: Recording?
}

/// The ScreenCaptureKit delegates. They are called off the main thread, so
/// they only hand the event to closures that hop to the main actor.
private final class RecordingEvents: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, Sendable {
    private let finished: @Sendable () -> Void
    private let outputFailed: @Sendable (any Error) -> Void
    private let streamStopped: @Sendable (any Error) -> Void

    init(
        finished: @escaping @Sendable () -> Void,
        outputFailed: @escaping @Sendable (any Error) -> Void,
        streamStopped: @escaping @Sendable (any Error) -> Void
    ) {
        self.finished = finished
        self.outputFailed = outputFailed
        self.streamStopped = streamStopped
    }

    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) { finished() }

    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: any Error) {
        outputFailed(error)
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { streamStopped(error) }
}
