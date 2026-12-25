import SwiftUI

@main
struct SafariCastApp: App {
    @StateObject private var controller = CastController()

    var body: some Scene {
        WindowGroup {
            RootView(controller: controller, discovery: controller.discovery)
                .onOpenURL { url in
                    controller.handleIncomingURL(url)
                }
        }
    }
}
