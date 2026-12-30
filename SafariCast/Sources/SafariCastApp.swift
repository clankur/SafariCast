import SwiftUI

@main
struct SafariCastApp: App {
    @StateObject private var controller = CastController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView(
                controller: controller,
                discovery: controller.discovery,
                sharePlay: controller.sharePlay,
                skipEngine: controller.skipEngine
            )
                .onOpenURL { url in
                    controller.handleIncomingURL(url)
                }
                .onChange(of: scenePhase, initial: true) { _, phase in
                    if phase == .active {
                        controller.handleAppDidBecomeActive()
                    } else if phase == .background {
                        controller.handleAppDidEnterBackground()
                    } else if phase == .inactive {
                        controller.handleAppWillResignActive()
                    }
                }
        }
    }
}
