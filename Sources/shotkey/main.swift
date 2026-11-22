// shotkey: Cmd+Shift+3 / Cmd+Shift+4 screenshots without the system
// screencapture process.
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

// Without the grant every capture fails. Ask once (the system shows its own
// prompt) and exit; launchd restarts the agent every 10 s until it is granted.
if !CGPreflightScreenCaptureAccess() {
    CGRequestScreenCaptureAccess()
    log("no Screen Recording permission: System Settings → Privacy & Security → Screen & System Audio Recording → shotkey")
    exit(1)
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
