import SwiftUI

@main
struct LastSocialApp: App {
    init() {
        PhoneSession.suppressRecoveryPhraseLogging()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
