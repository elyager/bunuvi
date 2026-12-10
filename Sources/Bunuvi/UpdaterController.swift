import AppKit
import Combine
import Foundation
import Sparkle
import SpeechCore

@MainActor
final class UpdaterController: NSObject, ObservableObject, SPUUpdaterDelegate {
    @Published private(set) var canCheckForUpdates = false
    @Published var automaticallyChecksForUpdates: Bool {
        didSet {
            updaterController?.updater.automaticallyChecksForUpdates = automaticallyChecksForUpdates
        }
    }
    @Published var includesBetaUpdates: Bool {
        didSet {
            UserDefaults.standard.includesBetaUpdates = includesBetaUpdates
        }
    }

    private var updaterController: SPUStandardUpdaterController?
    private var canCheckSubscription: AnyCancellable?

    var isAvailable: Bool { updaterController != nil }

    var versionSummary: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        switch (short, build) {
        case let (s?, b?) where !s.isEmpty && !b.isEmpty:
            return "Version \(s) (\(b))"
        case let (s?, _) where !s.isEmpty:
            return "Version \(s)"
        default:
            return "Development build"
        }
    }

    override init() {
        let initialBeta = UserDefaults.standard.includesBetaUpdates
        self.includesBetaUpdates = initialBeta
        self.automaticallyChecksForUpdates = false

        let bundle = Bundle.main
        let isAppBundle = bundle.bundleURL.pathExtension == "app"
        let feedURL = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let publicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let canStart = isAppBundle && !feedURL.isEmpty && !publicKey.isEmpty

        self.updaterController = nil
        super.init()

        if canStart {
            let controller = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: self,
                userDriverDelegate: nil
            )
            self.updaterController = controller
            self.automaticallyChecksForUpdates = controller.updater.automaticallyChecksForUpdates
            self.canCheckSubscription = controller.updater
                .publisher(for: \.canCheckForUpdates)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] canCheck in
                    self?.canCheckForUpdates = canCheck
                }
        } else {
            Log.app.info("Sparkle updater inactive (unbundled or missing SUFeedURL/SUPublicEDKey)")
        }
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
