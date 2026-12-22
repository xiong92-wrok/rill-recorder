import Carbon.HIToolbox
import Foundation

/// Global shortcuts use Control-Option so they do not collide with standard macOS
/// Command shortcuts or require the fn key on laptops whose F-keys are media keys.
enum AppShortcut {
    case toggleRecording
    case togglePause
    case addBookmark

    var id: UInt32 {
        switch self {
        case .toggleRecording: return 1
        case .togglePause: return 2
        case .addBookmark: return 3
        }
    }

    var keyCode: UInt32 {
        switch self {
        case .toggleRecording: return UInt32(kVK_ANSI_R)
        case .togglePause: return UInt32(kVK_ANSI_P)
        case .addBookmark: return UInt32(kVK_ANSI_B)
        }
    }

    var carbonModifiers: UInt32 {
        UInt32(controlKey | optionKey)
    }

    var displayName: String {
        switch self {
        case .toggleRecording: return "⌃⌥R"
        case .togglePause: return "⌃⌥P"
        case .addBookmark: return "⌃⌥B"
        }
    }
}

/// Registers a small set of system-wide recording shortcuts without third-party packages.
@MainActor
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    private var handlers: [UInt32: () -> Void] = [:]
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var eventHandler: EventHandlerRef?
    private(set) var registrationStatuses: [UInt32: OSStatus] = [:]

    private init() {}

    func install(toggleRecording: @escaping () -> Void, togglePause: @escaping () -> Void, addBookmark: @escaping () -> Void) {
        uninstall()
        installEventHandler()
        register(.toggleRecording, handler: toggleRecording)
        register(.togglePause, handler: togglePause)
        register(.addBookmark, handler: addBookmark)
    }

    func uninstall() {
        for ref in hotKeyRefs.values {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
        registrationStatuses.removeAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    fileprivate func dispatch(id: UInt32) {
        let action = handlers[id]
        DispatchQueue.main.async { action?() }
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            DispatchQueue.main.async {
                GlobalHotKeyManager.shared.dispatch(id: hotKeyID.id)
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, nil, &eventHandler)
    }

    private func register(_ shortcut: AppShortcut, handler: @escaping () -> Void) {
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x42544D4B), id: shortcut.id) // BTMK
        let status = RegisterEventHotKey(shortcut.keyCode, shortcut.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        registrationStatuses[shortcut.id] = status
        guard status == noErr, let ref else {
            fputs("Global hotkey \(shortcut.displayName) could not be registered (status \(status)).\n", stderr)
            return
        }
        handlers[shortcut.id] = handler
        hotKeyRefs[shortcut.id] = ref
    }
}
