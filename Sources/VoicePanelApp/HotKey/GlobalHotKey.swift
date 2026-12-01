import Carbon

final class GlobalHotKey {
    private static weak var activeInstance: GlobalHotKey?

    private var hotKeyRef: EventHotKeyRef?
    private var pasteLastRef: EventHotKeyRef?
    private var onPasteLast: (@MainActor () -> Void)?
    private var pasteLastPressed = false
    private var eventHandlerRef: EventHandlerRef?
    private var onPressed: (@MainActor () -> Void)?
    private var onReleased: (@MainActor () -> Void)?
    private var isPressed = false

    init() {
        Self.activeInstance = self
        installEventHandler()
    }

    deinit {
        unregister()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
        }
    }

    func register(
        preset: AppSettings.HotKeyPreset,
        onPressed: @escaping @MainActor () -> Void,
        onReleased: @escaping @MainActor () -> Void,
        onPasteLast: (@MainActor () -> Void)? = nil
    ) {
        unregister()
        self.onPressed = onPressed
        self.onReleased = onReleased
        self.onPasteLast = onPasteLast

        let mapping = Self.mapping(for: preset)
        let hotKeyID = EventHotKeyID(signature: OSType(0x5650_4E4C), id: 1)  // "VPNL"
        RegisterEventHotKey(
            mapping.keyCode,
            mapping.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if onPasteLast != nil {
            RegisterEventHotKey(
                UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey | shiftKey),
                EventHotKeyID(signature: OSType(0x5650_4E4C), id: 2),
                GetApplicationEventTarget(), 0, &pasteLastRef
            )
        }
    }

    func unregister() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
        }
        hotKeyRef = nil
        if let pasteLastRef { UnregisterEventHotKey(pasteLastRef) }
        pasteLastRef = nil
        pasteLastPressed = false
        isPressed = false
    }

    private func installEventHandler() {
        let eventTypes = [
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyPressed)
            ),
            EventTypeSpec(
                eventClass: OSType(kEventClassKeyboard),
                eventKind: UInt32(kEventHotKeyReleased)
            ),
        ]

        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return noErr }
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
            guard status == noErr, hotKeyID.signature == OSType(0x5650_4E4C),
                hotKeyID.id == 1 || hotKeyID.id == 2
            else { return noErr }
            let id = hotKeyID.id

            let kind = GetEventKind(event)
            Task { @MainActor in
                guard let instance = GlobalHotKey.activeInstance else { return }
                if id == 2 {
                    if kind == UInt32(kEventHotKeyPressed) {
                        instance.pasteLastPressed = true
                    } else if kind == UInt32(kEventHotKeyReleased), instance.pasteLastPressed {
                        instance.pasteLastPressed = false
                        instance.onPasteLast?()
                    }
                    return
                }
                switch kind {
                case UInt32(kEventHotKeyPressed):
                    guard !instance.isPressed else { return }
                    instance.isPressed = true
                    instance.onPressed?()
                case UInt32(kEventHotKeyReleased):
                    guard instance.isPressed else { return }
                    instance.isPressed = false
                    instance.onReleased?()
                default:
                    break
                }
            }
            return noErr
        }

        let status = eventTypes.withUnsafeBufferPointer { buffer in
            InstallEventHandler(
                GetApplicationEventTarget(),
                callback,
                buffer.count,
                buffer.baseAddress,
                nil,
                &eventHandlerRef
            )
        }
        if status != noErr {
            assertionFailure("Failed to install global hot-key event handler: \(status)")
        }
    }

    private static func mapping(for preset: AppSettings.HotKeyPreset) -> (keyCode: UInt32, modifiers: UInt32) {
        switch preset {
        case .controlOptionSpace:
            return (UInt32(kVK_Space), UInt32(controlKey | optionKey))
        case .commandShiftSpace:
            return (UInt32(kVK_Space), UInt32(cmdKey | shiftKey))
        case .controlShiftSpace:
            return (UInt32(kVK_Space), UInt32(controlKey | shiftKey))
        }
    }
}
