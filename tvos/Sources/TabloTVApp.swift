import SwiftUI
import AVFoundation

@main
struct TabloTVApp: App {
    @StateObject private var store = AppStore()

    init() {
        // A movie-playback audio session (with the "audio" background mode)
        // is what makes AVPlayerViewController offer native Picture in
        // Picture, and keeps the video playing in the system's floating
        // window after leaving the app.
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback)
        try? session.setActive(true)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}
