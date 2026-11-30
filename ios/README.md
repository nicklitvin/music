# Sheet Music for iPhone and iPad

A native SwiftUI client for the same backend the website uses
(`https://scrollsheetmusic.com`). It does what the web app does:
- **Library:** keep a library of sheets on the device.
- **Uploads:** upload a PDF for recognition.
- **Following:** follow along while you play, by tapping a line to say where you are.

**Why native:** the microphone. Safari routes `getUserMedia` through call-style voice processing (echo cancellation, noise suppression, automatic gain). That processing treats a held piano note as noise to remove. On an iPhone it made the playing about 20× quieter than the same phone's Voice Memos recording. This app opens the microphone with `AVAudioSession`'s `.measurement` mode, which switches that processing off (`Audio/AudioCapture.swift`).

## Building

Needs a Mac with Xcode 16 or later. The app targets iOS 18.

```bash
brew install xcodegen
cd ios
xcodegen            # writes SheetMusic.xcodeproj from project.yml
open SheetMusic.xcodeproj
```

In Xcode, open the SheetMusic target. Under *Signing & Capabilities*, pick your team; a free personal team is enough to run it on your own phone. Then build to your device. The simulator works for the library and the viewer, but it has no useful microphone.

Tests: ⌘U, or `xcodebuild test -scheme SheetMusic -destination 'platform=iOS Simulator,name=iPhone 16'`.

`project.yml` is the source of truth; the generated `.xcodeproj` and `Info.plist` are gitignored. Re-run `xcodegen` after adding or moving files.

**Without XcodeGen:**
1. Create a new iOS App project in Xcode (SwiftUI, Swift, iOS 18) called SheetMusic.
2. Delete its generated `ContentView.swift` and app file.
3. Drag the `SheetMusic/` folder in.
4. Add `NSMicrophoneUsageDescription` to the target's Info.

## How it is laid out

| Folder | What |
|---|---|
| `Model/` | Wire formats (`Models.swift`), on-device storage (`ScoreStore.swift`), and ports of the web app's onset and line grouping and follow policy (`ScoreLines.swift`, `FollowPolicy.swift`) |
| `Networking/` | `/api/process-score` (`APIClient.swift`), and the upload queue that survives relaunches and backend restarts (`UploadQueue.swift`) |
| `Audio/` | Microphone to 16 kHz PCM16 in 75 ms chunks (`AudioCapture.swift`), and the `/ws/track-audio` session (`TrackingSession.swift`) |
| `Viewer/` | The sheet: continuous scroll, tap a line, following (`ViewerModel.swift` holds the behaviour) |
| `Library/` | The scores list, upload and settings screens |

## Things that must stay in step with the rest of the repo

- **Onset grouping:** `buildOnsets` must group notes exactly as `backend/app/services/score_timeline.py` and `frontend/src/audio/positionTracking.ts` do. The server reports positions as an index into that sequence. `SheetMusicTests` has the frontend's cases ported. If the grouping changes there, change it here too.
- **Tracking protocol:** messages are INIT, then binary PCM, then HINT and VIEWPORT. See `backend/app/routers/audio_ws.py`.
- **Storage:** everything a score needs lives only on the device, under Application Support (`ScoreStore.swift` documents the layout). The server never keeps a sheet, the same zero-server-storage rule as the web app.

## Differences from the website

- **No access-code screen:** it's your app on your phone.
- **Input level meter:** shown next to Record, from the `rms` the server reports for each chunk. If it barely moves, the server can't hear you.
- **Screen stays awake:** while a sheet is open, the screen doesn't dim.
- **Uploads pause in the background:** iOS suspends the app, so an upload or a progress check stops while it's in the background. Both resume, or resubmit, when you come back. The server keeps the job either way.
