import AVFoundation
import AppKit
import ApplicationServices

enum Permissions {
    static var microphoneGranted: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    static var microphoneUndetermined: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined }
    static func requestMicrophone() { AVCaptureDevice.requestAccess(for: .audio) { _ in } }

    static func accessibilityGranted(prompt: Bool = false) -> Bool {
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary)
    }

    static func openAccessibilitySettings() { openPrivacy("Privacy_Accessibility") }
    static func openMicrophoneSettings() { openPrivacy("Privacy_Microphone") }

    private static func openPrivacy(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
