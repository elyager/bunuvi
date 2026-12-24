import CoreGraphics
import Foundation

struct KeyboardShortcut: Codable, Equatable {
    let modifierKeyCodes: Set<UInt16>
    let keyCode: UInt16?

    static let rightOption = KeyboardShortcut(modifierKeyCodes: [61], keyCode: nil)
    static let functionSpace = KeyboardShortcut(modifierKeyCodes: [63], keyCode: 49)
    static let controlOptionW = KeyboardShortcut(modifierKeyCodes: [59, 58], keyCode: 13)
    static let controlOptionCommandSpace = KeyboardShortcut(modifierKeyCodes: [59, 58, 55], keyCode: 49)

    private static let modifierOrder: [UInt16] = [63, 59, 62, 58, 61, 55, 54]

    var isValid: Bool { !modifierKeyCodes.isEmpty }

    var displayName: String {
        let modifiers = modifierKeyCodes.sorted {
            (Self.modifierOrder.firstIndex(of: $0) ?? .max) < (Self.modifierOrder.firstIndex(of: $1) ?? .max)
        }.map(keyName)
        return (keyCode.map { modifiers + [keyName($0)] } ?? modifiers).joined(separator: "+")
    }

    func matches(modifiers: Set<UInt16>, keyCode pressedKeyCode: UInt16?) -> Bool {
        modifierKeyCodes == modifiers && keyCode == pressedKeyCode
    }
}

private let keyNames: [UInt16: String] = [
    36: "Return", 48: "Tab", 49: "Space", 51: "Delete", 53: "Escape",
    54: "Right Command", 55: "Command", 56: "Shift", 57: "Caps Lock",
    58: "Option", 59: "Control", 60: "Right Shift", 61: "Right Option",
    62: "Right Control", 63: "Fn",
    123: "Left Arrow", 124: "Right Arrow", 125: "Down Arrow", 126: "Up Arrow",
]

func keyName(_ keyCode: UInt16) -> String {
    if let name = keyNames[keyCode] { return name }
    guard let source = CGEventSource(stateID: .hidSystemState),
          let event = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(keyCode), keyDown: true) else {
        return "Key \(keyCode)"
    }
    var length = 0
    var chars = [UniChar](repeating: 0, count: 4)
    event.keyboardGetUnicodeString(maxStringLength: chars.count, actualStringLength: &length, unicodeString: &chars)
    return length > 0 ? String(utf16CodeUnits: chars, count: length).uppercased() : "Key \(keyCode)"
}
