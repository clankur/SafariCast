import SwiftUI

@main
struct SafariCastApp: App {
    @StateObject private var controller = CastController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(controller: controller, discovery: controller.discovery, sharePlay: controller.sharePlay)
                .onOpenURL { url in
                    controller.handleIncomingURL(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        controller.reconnectIfNeeded()
                    } else if phase == .background || phase == .inactive {
                        controller.flushProgressNow()
                    }
                }
        }
    }
}
