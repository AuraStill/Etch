import Carbon.HIToolbox
import Foundation

public enum HotKeyError: LocalizedError {
    case invalid(String)
    case alreadyRegistered(String)
    case registrationFailed

    public var errorDescription: String? {
        switch self {
        case .invalid(let value): "快捷键格式无效：\(value)"
        case .alreadyRegistered(let value): "快捷键已被占用：\(value)"
        case .registrationFailed: "快捷键注册失败"
        }
    }
}

@MainActor
public final class HotKeyManager {
    public static let shared = HotKeyManager()

    public var onPress: (() -> Void)?
    public private(set) var current: String?

    private struct Registration {
        let id: UInt32
        let keyCode: UInt32
        let modifiers: UInt32
        let release: () -> Void
    }

    typealias Reserve = (UInt32, UInt32, UInt32, String) throws -> () -> Void
    private let reserve: Reserve
    private var registration: Registration?
    private var nextID: UInt32 = 1
    private var eventHandler: EventHandlerRef?
    nonisolated private static let signature: OSType = 0x45544348 // ETCH

    init(reserve: @escaping Reserve) {
        self.reserve = reserve
    }

    private convenience init() {
        self.init(reserve: Self.reserveCarbonHotKey)
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, _ in
                guard let event else { return OSStatus(eventNotHandledErr) }
                var identifier = EventHotKeyID()
                var size = MemoryLayout<EventHotKeyID>.size
                let status = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    size,
                    &size,
                    &identifier
                )
                guard status == noErr, identifier.signature == HotKeyManager.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let id = identifier.id
                DispatchQueue.main.async {
                    HotKeyManager.shared.deliverPress(id: id)
                }
                return noErr
            },
            1,
            &eventType,
            nil,
            &eventHandler
        )
    }

    #if compiler(>=6.2)
    isolated deinit {
        registration?.release()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }
    #else
    deinit {
        registration?.release()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
        }
    }
    #endif

    public func register(_ value: String) throws {
        try register(value, committing: {})
    }

    func register(_ value: String, committing commit: () throws -> Void) throws {
        let parsed = try Self.parse(value)
        let previous = registration
        if previous?.keyCode == parsed.keyCode && previous?.modifiers == parsed.modifiers {
            try commit()
            current = value
            return
        }
        let id = nextID
        nextID &+= 1
        let release = try reserve(parsed.keyCode, parsed.modifiers, id, value)
        do {
            try commit()
        } catch {
            release()
            throw error
        }
        registration = Registration(
            id: id, keyCode: parsed.keyCode, modifiers: parsed.modifiers, release: release
        )
        current = value
        previous?.release()
    }

    private static func reserveCarbonHotKey(
        keyCode: UInt32, modifiers: UInt32, id: UInt32, value: String
    ) throws -> () -> Void {
        let identifier = EventHotKeyID(
            signature: signature,
            id: id
        )
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            identifier,
            GetApplicationEventTarget(),
            UInt32(kEventHotKeyExclusive),
            &reference
        )
        guard status == noErr, let reference else {
            if let reference {
                UnregisterEventHotKey(reference)
            }
            if status == eventHotKeyExistsErr {
                throw HotKeyError.alreadyRegistered(value)
            }
            throw HotKeyError.registrationFailed
        }
        return { UnregisterEventHotKey(reference) }
    }

    func deliverPress(id: UInt32) {
        guard registration?.id == id else { return }
        onPress?()
    }

    public func unregister() {
        registration?.release()
        registration = nil
        current = nil
    }

    nonisolated public static func displayName(_ value: String) -> String {
        guard let shortcut = try? parse(value),
              let key = keyCodes.first(where: { $0.value == shortcut.keyCode })?.key else { return value }
        let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
        let prefix = symbols.compactMap { shortcut.modifiers & UInt32($0.0) != 0 ? $0.1 : nil }.joined()
        let names = ["space": "空格", "return": "↩", "tab": "⇥", "delete": "⌫"]
        return prefix + (names[key] ?? key.uppercased())
    }

    nonisolated static func parse(_ source: String) throws -> (keyCode: UInt32, modifiers: UInt32) {
        let parts = source
            .replacingOccurrences(of: "⌘", with: "Command+")
            .replacingOccurrences(of: "⇧", with: "Shift+")
            .replacingOccurrences(of: "⌃", with: "Control+")
            .replacingOccurrences(of: "⌥", with: "Alt+")
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard let key = parts.last else { throw HotKeyError.invalid(source) }
        var modifiers: UInt32 = 0
        for part in parts.dropLast() {
            switch part.lowercased() {
            case "command", "cmd", "super":
                modifiers |= UInt32(cmdKey)
            case "shift":
                modifiers |= UInt32(shiftKey)
            case "control", "ctrl":
                modifiers |= UInt32(controlKey)
            case "alt", "option", "opt":
                modifiers |= UInt32(optionKey)
            default:
                throw HotKeyError.invalid(source)
            }
        }
        guard modifiers != 0 else {
            throw HotKeyError.invalid("请包含 ⌘、⌥、⌃ 或 ⇧ 修饰键")
        }
        guard let keyCode = keyCodes[key.lowercased()] else {
            throw HotKeyError.invalid(source)
        }
        return (keyCode, modifiers)
    }

    nonisolated private static let keyCodes: [String: UInt32] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6,
        "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
        "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
        "o": 31, "u": 32, "i": 34, "p": 35, "return": 36, "l": 37,
        "j": 38, "k": 40, "n": 45, "m": 46, ".": 47, "tab": 48,
        "space": 49, "delete": 51,
    ]
}
