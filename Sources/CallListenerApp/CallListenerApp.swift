import SwiftUI

@main
struct CallListenerApp: App {
    @StateObject private var transcriber = SpeechTranscriber()

    var body: some Scene {
        WindowGroup("СОЗВОН") {
            ContentView()
                .environmentObject(transcriber)
                .frame(minWidth: 720, minHeight: 520)
                .task {
                    transcriber.refreshPermissionStatus()
                    transcriber.refreshWhisperAvailability()
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 740)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
