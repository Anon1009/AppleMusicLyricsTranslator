import Foundation
import Carbon.HIToolbox

@MainActor
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    private static let signature: OSType = 0x414D4C54 // 'AMLT'
    private static let toggleWindowID: UInt32 = 1
    private static let toggleClickThroughID: UInt32 = 2

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private var isRegistered = false

    var onToggleFloatingWindow: (() -> Void)?
    var onToggleClickThrough: (() -> Void)?

    private init() {}

    func setEnabled(_ enabled: Bool) {
        if enabled {
            register()
        } else {
            unregister()
        }
    }

    func register() {
        guard !isRegistered else { return }

        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, _ -> OSStatus in
                guard let eventRef else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr, hotKeyID.signature == GlobalHotKeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }

                let id = hotKeyID.id
                Task { @MainActor in
                    switch id {
                    case GlobalHotKeyManager.toggleWindowID:
                        GlobalHotKeyManager.shared.onToggleFloatingWindow?()
                    case GlobalHotKeyManager.toggleClickThroughID:
                        GlobalHotKeyManager.shared.onToggleClickThrough?()
                    default:
                        break
                    }
                }
                return noErr
            },
            1,
            &eventSpec,
            nil,
            &eventHandlerRef
        )

        guard status == noErr else { return }

        let modifiers = UInt32(cmdKey | shiftKey)
        registerOne(keyCode: UInt32(kVK_ANSI_L), modifiers: modifiers, id: Self.toggleWindowID)
        registerOne(keyCode: UInt32(kVK_ANSI_K), modifiers: modifiers, id: Self.toggleClickThroughID)
        isRegistered = true
    }

    func unregister() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()

        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
        isRegistered = false
    }

    private func registerOne(keyCode: UInt32, modifiers: UInt32, id: UInt32) {
        var hotKeyRef: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr, let ref = hotKeyRef {
            hotKeyRefs.append(ref)
        }
    }
}
