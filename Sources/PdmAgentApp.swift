import SwiftUI

@main
struct PdmAgentApp: App {
    @StateObject private var client = PdmClient()

    var body: some Scene {
        WindowGroup {
            ContentView(client: client)
                .onAppear { client.start() }
        }
    }
}
