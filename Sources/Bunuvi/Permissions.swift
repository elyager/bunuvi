import AVFoundation
import AppKit
import ApplicationServices

enum Permissions {
    private static let privacySettingsBase = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension"

    static var microphoneGranted: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    /// True while macOS has never shown the mic consent sheet — in that state
    /// `requestMicrophone()` can prompt directly; afterwards only System
    /// Settings can change the answer.
    static var microphoneUndetermined: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
    }

    static func requestMicrophone() {
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
    }

    static func accessibilityGranted(prompt: Bool = false) -> Bool {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func openAccessibilitySettings() {
        openPrivacySettings(anchor: "Privacy_Accessibility")
    }

    static func openMicrophoneSettings() {
        openPrivacySettings(anchor: "Privacy_Microphone")
    }

    private static func openPrivacySettings(anchor: String) {
        guard let url = URL(string: "\(privacySettingsBase)?\(anchor)") else { return }
        NSWorkspace.shared.open(url)
    }
}
