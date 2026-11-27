import Carbon
import AppKit

/// Global shortcut via Carbon RegisterEventHotKey (no Input Monitoring permission needed).
/// Configurable with `defaults write local.spacerecall.SpaceRecall hotKeyCode -int <code>` / `hotKeyModifiers -int <mask>`.
final class HotKey {
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    static var keyCode: UInt32 { UInt32(UserDefaults.standard.object(forKey: "hotKeyCode") as? Int ?? kVK_ANSI_R) }
    static var modifiers: UInt32 { UInt32(UserDefaults.standard.object(forKey: "hotKeyModifiers") as? Int ?? (cmdKey | optionKey | controlKey)) }

    /// Menu representation of the configured shortcut.
    static var menuEquivalent: (String, NSEvent.ModifierFlags) {
        let m = modifiers
        var flags: NSEvent.ModifierFlags = []
        if m & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if m & UInt32(optionKey) != 0 { flags.insert(.option) }
        if m & UInt32(controlKey) != 0 { flags.insert(.control) }
        if m & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        let letters: [UInt32: String] = [UInt32(kVK_ANSI_R): "r", UInt32(kVK_ANSI_S): "s", UInt32(kVK_ANSI_W): "w", UInt32(kVK_ANSI_D): "d"]
        return (letters[keyCode] ?? "", flags)
    }

    init(action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, ctx in
            guard let ctx else { return noErr }
            Unmanaged<HotKey>.fromOpaque(ctx).takeUnretainedValue().action()
            return noErr
        }, 1, &spec, me, &handler)
        let id = EventHotKeyID(signature: OSType(0x5352_4331), id: 1)  // 'SRC1'
        let err = RegisterEventHotKey(Self.keyCode, Self.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        if err != noErr { NSLog("SpaceRecall: hotkey registration failed \(err)") }
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}
