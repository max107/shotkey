import Carbon.HIToolbox

/// The four system screenshot shortcuts. "Alt" is the Control variant, which
/// sends the shot to the other destination (clipboard instead of a file, or
/// the other way round), as in macOS.
enum Action: UInt32 {
    case screen = 1  // Cmd+Shift+3
    case screenAlt  // Ctrl+Cmd+Shift+3
    case area  // Cmd+Shift+4
    case areaAlt  // Ctrl+Cmd+Shift+4

    var isAlt: Bool { self == .screenAlt || self == .areaAlt }
}

/// Global hotkeys through Carbon RegisterEventHotKey: no Accessibility grant
/// and no event tap. The system shortcuts with the same keys must be turned
/// off, or the system takes the press first.
enum HotKeys {
    nonisolated(unsafe) private static var handler: ((Action) -> Void)?
    nonisolated(unsafe) private static var refs: [EventHotKeyRef] = []

    static func install(_ handler: @escaping (Action) -> Void) {
        self.handler = handler

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                var id = EventHotKeyID()
                let status = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
                if status == noErr, let action = Action(rawValue: id.id) {
                    HotKeys.handler?(action)
                }
                return noErr
            }, 1, &spec, nil, nil)
        if status != noErr {
            log("InstallEventHandler failed: \(status)")
        }

        let base = UInt32(cmdKey | shiftKey)
        let ctrl = base | UInt32(controlKey)
        register(kVK_ANSI_3, base, .screen)
        register(kVK_ANSI_3, ctrl, .screenAlt)
        register(kVK_ANSI_4, base, .area)
        register(kVK_ANSI_4, ctrl, .areaAlt)
    }

    private static func register(_ key: Int, _ modifiers: UInt32, _ action: Action) {
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x7368_6B79), id: action.rawValue)  // 'shky'
        let status = RegisterEventHotKey(UInt32(key), modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            refs.append(ref)
        } else {
            log("RegisterEventHotKey \(action) failed: \(status)")
        }
    }
}
