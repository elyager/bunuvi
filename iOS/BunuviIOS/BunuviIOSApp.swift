import BunuviShared
import SpeechCore
import SwiftUI

@main
struct BunuviIOSApp: App {
    @StateObject private var viewModel = IOSDictationViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView(viewModel: viewModel)
                .onOpenURL { url in
                    viewModel.handleIncomingURL(url)
                }
        }
    }
}
