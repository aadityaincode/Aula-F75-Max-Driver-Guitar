import AppKit
import AulaCore
import Carbon.HIToolbox

/// System-wide shortcuts that turn Guitar Mode on and off while the app runs
/// in the background (Carbon hot keys: no extra permission needed).
///
/// The keyboard handles Fn combinations itself, so Fn+G can't be seen
/// directly. Instead the keyboard's Fn layer maps G to F18 (set up once over
/// USB-C), and the app listens for F18. ⌃⌥⌘G works without any setup.
@MainActor
final class GuitarShortcut {
    /// What Fn+G sends once set up: F18 (HID usage 0x6D).
    nonisolated static let fnLayerKey = "G"
    nonisolated static let fnLayerAction = KeymapAction.key(0x6d)

    private let action: () -> Void
    private var hotKeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?

    init(action: @escaping () -> Void) {
        self.action = action
    }

    var isRegistered: Bool { !hotKeys.isEmpty }

    func register() {
        guard hotKeys.isEmpty else { return }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        // The event dispatcher target (not the application target) receives
        // hot keys while another app is in front.
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            let shortcut = Unmanaged<GuitarShortcut>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { shortcut.action() }
            return noErr
        }, 1, &eventType, context, &handler)

        // F18 (from Fn+G) and ⌃⌥⌘G.
        let keys: [(code: Int, modifiers: Int)] = [
            (kVK_F18, 0),
            (kVK_ANSI_G, controlKey | optionKey | cmdKey),
        ]
        for (index, key) in keys.enumerated() {
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x4155_4C47), id: UInt32(index + 1)) // "AULG"
            if RegisterEventHotKey(UInt32(key.code), UInt32(key.modifiers), id, GetEventDispatcherTarget(), 0, &ref) == noErr,
               let ref {
                hotKeys.append(ref)
            }
        }
    }

    func unregister() {
        hotKeys.forEach { UnregisterEventHotKey($0) }
        hotKeys.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }
}
