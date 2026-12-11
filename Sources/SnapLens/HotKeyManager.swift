import AppKit
import Carbon
import Foundation

enum HotKeyError: LocalizedError {
    case duplicateBinding
    case systemConflict(String)

    var errorDescription: String? {
        switch self {
        case .duplicateBinding:
            return "两项功能不能使用相同的快捷键"
        case .systemConflict(let label):
            return "快捷键 \(label) 已被系统或其他软件占用，已保留原设置"
        }
    }
}

/// 基于 Carbon RegisterEventHotKey 的轻量全局快捷键管理器（无需辅助功能或输入监控权限）
final class HotKeyManager {
    static let shared = HotKeyManager()

    private static let windowActionID: UInt32 = 1
    private static let regionActionID: UInt32 = 2
    private static let overlayEscapeID: UInt32 = 99

    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var savedBindings: [UInt32: HotKeyBinding] = [:]
    private var handlers: [UInt32: () -> Void] = [:]
    private var eventHandlerRef: EventHandlerRef?
    private var isSuspended: Bool = false
    private var currentEscapeOwnerID: UUID?

    private init() {
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ -> OSStatus in
            guard let event else { return noErr }
            var hkID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if status == noErr {
                let id = hkID.id
                DispatchQueue.main.async {
                    HotKeyManager.shared.fireOnMain(id: id)
                }
            }
            return noErr
        }

        _ = InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventSpec,
            nil,
            &eventHandlerRef
        )
    }

    func configureHandlers(onWindowTranslate: @escaping () -> Void, onRegionTranslate: @escaping () -> Void) {
        handlers[Self.windowActionID] = onWindowTranslate
        handlers[Self.regionActionID] = onRegionTranslate
    }

    /// 原子性验证并注册一对主快捷键；若重复或被系统其他软件占用则完整回滚原绑定
    @discardableResult
    func applyMainPair(window: HotKeyBinding, region: HotKeyBinding) -> Result<Void, HotKeyError> {
        if window == region {
            return .failure(.duplicateBinding)
        }

        let oldWin = savedBindings[Self.windowActionID]
        let oldReg = savedBindings[Self.regionActionID]

        unregisterRef(for: Self.windowActionID)
        unregisterRef(for: Self.regionActionID)

        guard let winRef = tryInstallCarbonHotKey(id: Self.windowActionID, binding: window) else {
            restorePreviousPair(oldWin: oldWin, oldReg: oldReg)
            return .failure(.systemConflict(HotKeyFormatter.displayString(for: window)))
        }

        guard let regRef = tryInstallCarbonHotKey(id: Self.regionActionID, binding: region) else {
            UnregisterEventHotKey(winRef)
            restorePreviousPair(oldWin: oldWin, oldReg: oldReg)
            return .failure(.systemConflict(HotKeyFormatter.displayString(for: region)))
        }

        savedBindings[Self.windowActionID] = window
        savedBindings[Self.regionActionID] = region

        if isSuspended {
            // 录制态下仅用真注册检验可用性，验证通过后暂挂起，待录制结束统一恢复
            UnregisterEventHotKey(winRef)
            UnregisterEventHotKey(regRef)
        } else {
            hotKeyRefs[Self.windowActionID] = winRef
            hotKeyRefs[Self.regionActionID] = regRef
        }

        return .success(())
    }

    /// 仅由「整窗透视层」按实例令牌挂载临时全局 Esc；框选卡片不挂全局 Esc，避免抢占其他软件按键
    func registerOverlayEscape(ownerID: UUID, action: @escaping () -> Void) {
        unregisterRef(for: Self.overlayEscapeID)
        currentEscapeOwnerID = ownerID
        let escBinding = HotKeyBinding(keyCode: UInt32(kVK_Escape), carbonModifiers: 0)
        savedBindings[Self.overlayEscapeID] = escBinding
        handlers[Self.overlayEscapeID] = action
        if !isSuspended, let ref = tryInstallCarbonHotKey(id: Self.overlayEscapeID, binding: escBinding) {
            hotKeyRefs[Self.overlayEscapeID] = ref
        }
    }

    func unregisterOverlayEscape(ownerID: UUID) {
        guard currentEscapeOwnerID == ownerID else { return }
        currentEscapeOwnerID = nil
        unregisterRef(for: Self.overlayEscapeID)
        savedBindings.removeValue(forKey: Self.overlayEscapeID)
        handlers.removeValue(forKey: Self.overlayEscapeID)
    }

    func suspendAll() {
        guard !isSuspended else { return }
        isSuspended = true
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
    }

    func resumeAll() {
        guard isSuspended else { return }
        isSuspended = false
        for (id, binding) in savedBindings {
            if let ref = tryInstallCarbonHotKey(id: id, binding: binding) {
                hotKeyRefs[id] = ref
            }
        }
    }

    private func unregisterRef(for id: UInt32) {
        if let existing = hotKeyRefs[id] {
            UnregisterEventHotKey(existing)
            hotKeyRefs.removeValue(forKey: id)
        }
    }

    private func restorePreviousPair(oldWin: HotKeyBinding?, oldReg: HotKeyBinding?) {
        if let oldWin {
            savedBindings[Self.windowActionID] = oldWin
            if !isSuspended, let r = tryInstallCarbonHotKey(id: Self.windowActionID, binding: oldWin) {
                hotKeyRefs[Self.windowActionID] = r
            }
        }
        if let oldReg {
            savedBindings[Self.regionActionID] = oldReg
            if !isSuspended, let r = tryInstallCarbonHotKey(id: Self.regionActionID, binding: oldReg) {
                hotKeyRefs[Self.regionActionID] = r
            }
        }
    }

    private func tryInstallCarbonHotKey(id: UInt32, binding: HotKeyBinding) -> EventHotKeyRef? {
        guard eventHandlerRef != nil else { return nil }
        let hotKeyID = EventHotKeyID(signature: OSType(0x534E504C), id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        return status == noErr ? ref : nil
    }

    private func fireOnMain(id: UInt32) {
        // 派发到主线程后再次复核当前未被挂起且绑定仍有效
        guard !isSuspended, savedBindings[id] != nil, let handler = handlers[id] else { return }
        handler()
    }
}

enum HotKeyFormatter {
    private static let keyCodeLabels: [UInt32: (display: String, menuEq: String)] = [
        UInt32(kVK_ANSI_A): ("A", "a"),
        UInt32(kVK_ANSI_B): ("B", "b"),
        UInt32(kVK_ANSI_C): ("C", "c"),
        UInt32(kVK_ANSI_D): ("D", "d"),
        UInt32(kVK_ANSI_E): ("E", "e"),
        UInt32(kVK_ANSI_F): ("F", "f"),
        UInt32(kVK_ANSI_G): ("G", "g"),
        UInt32(kVK_ANSI_H): ("H", "h"),
        UInt32(kVK_ANSI_I): ("I", "i"),
        UInt32(kVK_ANSI_J): ("J", "j"),
        UInt32(kVK_ANSI_K): ("K", "k"),
        UInt32(kVK_ANSI_L): ("L", "l"),
        UInt32(kVK_ANSI_M): ("M", "m"),
        UInt32(kVK_ANSI_N): ("N", "n"),
        UInt32(kVK_ANSI_O): ("O", "o"),
        UInt32(kVK_ANSI_P): ("P", "p"),
        UInt32(kVK_ANSI_Q): ("Q", "q"),
        UInt32(kVK_ANSI_R): ("R", "r"),
        UInt32(kVK_ANSI_S): ("S", "s"),
        UInt32(kVK_ANSI_T): ("T", "t"),
        UInt32(kVK_ANSI_U): ("U", "u"),
        UInt32(kVK_ANSI_V): ("V", "v"),
        UInt32(kVK_ANSI_W): ("W", "w"),
        UInt32(kVK_ANSI_X): ("X", "x"),
        UInt32(kVK_ANSI_Y): ("Y", "y"),
        UInt32(kVK_ANSI_Z): ("Z", "z"),
        UInt32(kVK_ANSI_0): ("0", "0"),
        UInt32(kVK_ANSI_1): ("1", "1"),
        UInt32(kVK_ANSI_2): ("2", "2"),
        UInt32(kVK_ANSI_3): ("3", "3"),
        UInt32(kVK_ANSI_4): ("4", "4"),
        UInt32(kVK_ANSI_5): ("5", "5"),
        UInt32(kVK_ANSI_6): ("6", "6"),
        UInt32(kVK_ANSI_7): ("7", "7"),
        UInt32(kVK_ANSI_8): ("8", "8"),
        UInt32(kVK_ANSI_9): ("9", "9"),
        UInt32(kVK_Space): ("Space", " "),
        UInt32(kVK_ANSI_Grave): ("`", "`"),
        UInt32(kVK_ANSI_Minus): ("-", "-"),
        UInt32(kVK_ANSI_Equal): ("=", "="),
        UInt32(kVK_ANSI_LeftBracket): ("[", "["),
        UInt32(kVK_ANSI_RightBracket): ("]", "]"),
        UInt32(kVK_ANSI_Semicolon): (";", ";"),
        UInt32(kVK_ANSI_Quote): ("'", "'"),
        UInt32(kVK_ANSI_Comma): (",", ","),
        UInt32(kVK_ANSI_Period): (".", "."),
        UInt32(kVK_ANSI_Slash): ("/", "/"),
        UInt32(kVK_ANSI_Backslash): ("\\", "\\"),
        UInt32(kVK_F1): ("F1", String(UnicodeScalar(NSF1FunctionKey)!)),
        UInt32(kVK_F2): ("F2", String(UnicodeScalar(NSF2FunctionKey)!)),
        UInt32(kVK_F3): ("F3", String(UnicodeScalar(NSF3FunctionKey)!)),
        UInt32(kVK_F4): ("F4", String(UnicodeScalar(NSF4FunctionKey)!)),
        UInt32(kVK_F5): ("F5", String(UnicodeScalar(NSF5FunctionKey)!)),
        UInt32(kVK_F6): ("F6", String(UnicodeScalar(NSF6FunctionKey)!)),
        UInt32(kVK_F7): ("F7", String(UnicodeScalar(NSF7FunctionKey)!)),
        UInt32(kVK_F8): ("F8", String(UnicodeScalar(NSF8FunctionKey)!)),
        UInt32(kVK_F9): ("F9", String(UnicodeScalar(NSF9FunctionKey)!)),
        UInt32(kVK_F10): ("F10", String(UnicodeScalar(NSF10FunctionKey)!)),
        UInt32(kVK_F11): ("F11", String(UnicodeScalar(NSF11FunctionKey)!)),
        UInt32(kVK_F12): ("F12", String(UnicodeScalar(NSF12FunctionKey)!))
    ]

    private static let functionKeyCodes: Set<UInt32> = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12)
    ]

    static func displayString(for binding: HotKeyBinding) -> String {
        var parts: [String] = []
        if (binding.carbonModifiers & UInt32(controlKey)) != 0 { parts.append("⌃") }
        if (binding.carbonModifiers & UInt32(optionKey)) != 0 { parts.append("⌥") }
        if (binding.carbonModifiers & UInt32(shiftKey)) != 0 { parts.append("⇧") }
        if (binding.carbonModifiers & UInt32(cmdKey)) != 0 { parts.append("⌘") }
        let keyLabel = keyCodeLabels[binding.keyCode]?.display ?? "Key\(binding.keyCode)"
        parts.append(keyLabel)
        return parts.joined(separator: " ")
    }

    static func applyToMenuItem(_ item: NSMenuItem, binding: HotKeyBinding) {
        item.keyEquivalent = keyCodeLabels[binding.keyCode]?.menuEq ?? ""
        var mask: NSEvent.ModifierFlags = []
        if (binding.carbonModifiers & UInt32(controlKey)) != 0 { mask.insert(.control) }
        if (binding.carbonModifiers & UInt32(optionKey)) != 0 { mask.insert(.option) }
        if (binding.carbonModifiers & UInt32(shiftKey)) != 0 { mask.insert(.shift) }
        if (binding.carbonModifiers & UInt32(cmdKey)) != 0 { mask.insert(.command) }
        item.keyEquivalentModifierMask = mask
    }

    static func binding(from event: NSEvent) -> HotKeyBinding? {
        let code = UInt32(event.keyCode)
        guard keyCodeLabels[code] != nil else { return nil }

        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        var carbonMods: UInt32 = 0
        if flags.contains(.control) { carbonMods |= UInt32(controlKey) }
        if flags.contains(.option) { carbonMods |= UInt32(optionKey) }
        if flags.contains(.shift) { carbonMods |= UInt32(shiftKey) }
        if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }

        if carbonMods == 0 && !functionKeyCodes.contains(code) {
            return nil
        }

        return HotKeyBinding(keyCode: code, carbonModifiers: carbonMods)
    }
}
