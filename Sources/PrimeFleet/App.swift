import SwiftUI

@main
struct PrimeFleetApp: App {
    var body: some Scene {
        WindowGroup {
            NavigationSplitView {
                // Sidebar: one row per bot once the roster lands (issue #6).
                List { }
                .navigationSplitViewColumnWidth(min: 180, ideal: 220)
            } detail: {
                // Conversation pane: the selected bot's transcript and input box (issue #6).
                ContentUnavailableView("No bot selected", systemImage: "message")
            }
        }
    }
}
