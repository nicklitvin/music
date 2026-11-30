import SwiftUI

@main
struct SheetMusicApp: App {
    @State private var store: ScoreStore
    @State private var uploads: UploadQueue
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let store = ScoreStore()
        _store = State(initialValue: store)
        _uploads = State(initialValue: UploadQueue(store: store))
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(store)
                .environment(uploads)
                .task { uploads.resumeAll() }
        }
        .onChange(of: scenePhase) { _, phase in
            // Back from the background: check on uploads now, not at the
            // next poll (which may be a minute off after backoff).
            if phase == .active { uploads.wake() }
        }
    }
}
