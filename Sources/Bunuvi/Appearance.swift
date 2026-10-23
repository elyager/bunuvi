import AppKit
import SwiftUI

extension Color {
    static let bunuviSurface = bunuviColor(light: 0xFAFBF8, dark: 0x182320)
    static let bunuviText = bunuviColor(light: 0x203A32, dark: 0xEFF5F0)
    static let bunuviSecondaryText = bunuviColor(light: 0x596D64, dark: 0xACBEB4)
    static let bunuviAccent = bunuviColor(light: 0x247A63, dark: 0x8CD9BC)
    static let bunuviControl = bunuviColor(light: 0xEAF1EB, dark: 0x22362D)
    static let bunuviBorder = bunuviColor(light: 0xC8D6CC, dark: 0x40594C)
    static let bunuviWarning = bunuviColor(light: 0x8A4200, dark: 0xFFC477)

    /// Opaque colors keep text readable regardless of the desktop behind the app.
    private static func bunuviColor(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255,
                green: CGFloat((rgb >> 8) & 0xFF) / 255,
                blue: CGFloat(rgb & 0xFF) / 255,
                alpha: 1
            )
        })
    }
}
