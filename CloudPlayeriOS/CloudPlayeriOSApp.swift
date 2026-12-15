import SwiftUI

@main
struct CloudPlayeriOSApp: App {
    @State private var controller = AppController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            iOSRootView(controller: controller)
                .task {
                    controller.start()
                    iOSFoldBackdropRenderer.warmUp()
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .background, controller.sessionStore.state == .signedIn {
                controller.playbackPersistence.saveNow()
            }
        }
    }
}
