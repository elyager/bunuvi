import AppKit
import Combine
import Foundation
import Sparkle
import SpeechCore

@MainActor
final class UpdaterController: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var canCheckForUpdates = false
    @Published var automaticallyChecksForUpdates = false {
        didSet { updaterController?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates }
    }
    @Published var includesBetaUpdates: Bool {
        didSet { UserDefaults.standard.includesBetaUpdates = includesBetaUpdates }
    }

    private var updaterController: SPUStandardUpdaterController?
    private var canCheckSubscription: AnyCancellable?

    var isAvailable: Bool { updaterController != nil }

    var versionSummary: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        if !short.isEmpty && !build.isEmpty { return "v\(short) (\(build))" }
        return short.isEmpty ? "Dev" : "v\(short)"
    }

    var shortVersion: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        return short.isEmpty ? "Dev" : "v\(short)"
    }

    override init() {
        includesBetaUpdates = UserDefaults.standard.includesBetaUpdates
        super.init()

        let info = Bundle.main.infoDictionary
        let feedURL = (info?["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let publicKey = (info?["SUPublicEDKey"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard Bundle.main.bundleURL.pathExtension == "app", !feedURL.isEmpty, !publicKey.isEmpty else {
            Log.app.info("Sparkle updater inactive (unbundled or missing SUFeedURL/SUPublicEDKey)")
            return
        }
        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
        updaterController = controller
        automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
        canCheckSubscription = controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.canCheckForUpdates = $0 }
    }

    func checkForUpdates() {
        guard let updaterController else { return }
        NSApp.activate(ignoringOtherApps: true)
        updaterController.checkForUpdates(nil)
    }

    nonisolated func allowedChannels(for updater: SPUUpdater) -> Set<String> {
        UserDefaults.standard.includesBetaUpdates ? ["beta"] : []
    }
}
