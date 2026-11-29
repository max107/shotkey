// shotkey: Cmd+Shift+4 screenshots and Cmd+Shift+3 silent screen recordings
// without the system screencapture process.
//
// /usr/sbin/screencapture links AudioToolbox and asks AudioComponentRegistrar
// for components at launch. When the registrar has idled out, its cold start
// runs CarbonComponentScanner.x86-64 under Rosetta and the crosshair appears
// ~2 s late. shotkey stays resident, owns the hotkeys and captures through
// ScreenCaptureKit, so a key press starts no process at all.
import AppKit
import Carbon.HIToolbox

setvbuf(stderr, nil, _IOLBF, 0)

func log(_ message: String) {
    let stamp = ISO8601DateFormatter.string(
        from: Date(), timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
    FileHandle.standardError.write("\(stamp) shotkey: \(message)\n".data(using: .utf8)!)
}

// Without the grant every capture fails. Every CGRequestScreenCaptureAccess
// call shows the system prompt again, so ask once and wait in this process;
// exiting here would make launchd restart the agent and prompt every 10 s.
// The grant usually shows up only in a new process: exit when it does, and
// launchd (KeepAlive) starts the agent again.
if !CGPreflightScreenCaptureAccess() {
    CGRequestScreenCaptureAccess()
    log("no Screen Recording permission: System Settings → Privacy & Security → Screen & System Audio Recording → shotkey")
    while !CGPreflightScreenCaptureAccess() {
        sleep(10)
    }
    log("Screen Recording granted, restarting")
    exit(0)
}

// top-level code runs on the main thread
MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let controller = Controller()
    // Carbon delivers hotkey events on the main run loop
    HotKeys.install { action in
        MainActor.assumeIsolated { controller.handle(action) }
    }
    log("ready")
    app.run()
}
