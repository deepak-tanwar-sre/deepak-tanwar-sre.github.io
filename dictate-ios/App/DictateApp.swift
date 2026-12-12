import SwiftUI

@main
struct DictateApp: App {
    @StateObject private var engine = DictationEngine.shared

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(engine)
                .onOpenURL { engine.handle(url: $0) }   // dictate://start from the keyboard
        }
    }
}
