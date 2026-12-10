import CoreGraphics
import Foundation

struct KeyboardShortcut: Codable, Equatable {
    let modifierKeyCodes: Set<UInt16>
    let keyCode: UInt16?

    static let rightOption = KeyboardShortcut(modifierKeyCodes: [61], keyCode: nil)
    static let functionSpace = KeyboardShortcut(modifierKeyCodes: [63], keyCode: 49)
    static let controlOptionW = KeyboardShortcut(modifierKeyCodes: [59, 58], keyCode: 13)

    var isValid: Bool { !modifierKeyCodes.isEmpty }

    var displayName: String {
        let modifiers = modifierKeyCodes.sorted(by: modifierOrder).map(keyName)
        guard let keyCode else { return modifiers.joined(separator: "+") }
        return (modifiers + [keyName(keyCode)]).joined(separator: "+")
    }

    func matches(modifiers: Set<UInt16>, keyCode pressedKeyCode: UInt16?) -> Bool {
        modifierKeyCodes == modifiers && keyCode == pressedKeyCode
    }
}

private let modifierOrder: (UInt16, UInt16) -> Bool = { lhs, rhs in
    let order: [UInt16] = [63, 59, 62, 58, 61, 55, 54]
    return (order.firstIndex(of: lhs) ?? .max) < (order.firstIndex(of: rhs) ?? .max)
}

func keyName(_ keyCode: UInt16) -> String {
    switch keyCode {
    case 54: return "Right Command"
    case 55: return "Command"
    case 56: return "Shift"
    case 57: return "Caps Lock"
    case 58: return "Option"
    case 59: return "Control"
    case 60: return "Right Shift"
    case 61: return "Right Option"
    case 62: return "Right Control"
    case 63: return "Fn"
    case 36: return "Return"
    case 48: return "Tab"
    case 49: return "Space"
    case 51: return "Delete"
    case 53: return "Escape"
    case 123: return "Left Arrow"
    case 124: return "Right Arrow"
    case 125: return "Down Arrow"
    case 126: return "Up Arrow"
    default:
        return keyCodeToString(keyCode) ?? "Key \(keyCode)"
    }
}

private func keyCodeToString(_ keyCode: UInt16) -> String? {
    guard let source = CGEventSource(stateID: .hidSystemState),
          let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true)
    else { return nil }
    var length = 0
    var characters = [UniChar](repeating: 0, count: 4)
    event.keyboardGetUnicodeString(maxStringLength: characters.count, actualStringLength: &length, unicodeString: &characters)
    guard length > 0 else { return nil }
    return String(utf16CodeUnits: characters, count: length).uppercased()
}
