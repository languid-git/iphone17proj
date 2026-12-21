import SwiftUI

@main
struct MPDClientApp: App {
    @StateObject private var model = PlayerModel()
    @StateObject private var store = ProfileStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.clock)
                .environmentObject(store)
                .onAppear {
                    if let profile = store.selected { model.connect(to: profile) }
                }
        }
    }
}
