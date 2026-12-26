import SwiftUI

@main
struct LumenDropApp: App {
    var body: some Scene {
        WindowGroup("LumenDrop") {
            ContentView()
                .frame(minWidth: 820, minHeight: 560)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 640)
    }
}
