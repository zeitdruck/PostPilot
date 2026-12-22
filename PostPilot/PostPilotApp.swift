import SwiftUI

@main
struct PostPilotApp: App {
    @StateObject private var folders = FolderStore()
    @StateObject private var chatgpt = ChatGPTService()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(folders)
                .environmentObject(chatgpt)
        }
    }
}
