import SwiftUI

@main
struct OmniBridgeApp: App {
    @StateObject private var bridge = BridgeClient()

    var body: some Scene {
        WindowGroup {
            ContentView(bridge: bridge, runtime: bridge.runtime)
                .onOpenURL { url in
                    bridge.handleIncomingURL(url)
                }
        }
    }
}
