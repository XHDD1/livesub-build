import SwiftUI

@main
struct LiveSubApp: App {
    @StateObject private var settings = AppSettings()
    @StateObject private var engine = SubtitleEngine()

    init() {
        #if targetEnvironment(simulator)
        SelfTest.run()
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(settings)
                .environmentObject(engine)
                .preferredColorScheme(.dark)
        }
    }
}
