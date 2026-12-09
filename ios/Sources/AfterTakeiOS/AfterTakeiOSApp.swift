import SwiftUI

@main
struct AfterTakeiOSApp: App {
    @StateObject private var store = MobileAppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LibraryView(store: store)
                .onOpenURL { url in
                    store.handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    store.handleScenePhaseChanged(phase)
                }
        }
    }
}
