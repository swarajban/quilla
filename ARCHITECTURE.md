# Quilla architecture

Quilla is one person's meeting recorder: a Mac app that captures and reads meetings, an optional private library on Fly with a browser reader and a read-only MCP endpoint, and an iPhone app. This page maps the code, the data each part owns, and where data may travel. The per-product READMEs hold setup and operating detail: [Mac](README.md), [native Mac TestFlight build](macos/README.md), [iPhone](ios/README.md), [library server](server/README.md), [Mac library sync](docs/mac-library-sync.md).

## Parts

```mermaid
flowchart LR
  subgraph Mac["Mac app (Sources/quill)"]
    capture["Audio capture"] --> session["RecordingSession"]
    session --> coordinator["TranscriptionCoordinator"]
    coordinator --> summarizer["Summarizer"]
    coordinator --> folder[("Meeting folder")]
    summarizer --> folder
    folder --> library["MeetingLibrary and reader"]
    folder --> sync["LibrarySync (opt in)"]
  end
  subgraph Phone["iPhone app (ios)"]
    recorder["Recorder"] --> drafts[("Text drafts")]
  end
  subgraph Fly["Library server (server)"]
    api["Recorder API"] --> store[("JSON store")]
    store --> web["Browser reader"]
    store --> mcp["MCP: list, search, get"]
  end
  coordinator -- "audio" --> stt["Transcription provider"]
  summarizer -- "text" --> llm["Summary provider"]
  recorder -- "audio" --> stt
  sync -- "text" --> api
  drafts -- "text" --> api
```

Audio goes only to the transcription provider the user configured. Text goes only to the configured summary provider and, when library sync is on, to the user's own library. The library server never receives audio, provider keys or local paths.

## Mac app

One Swift 6 executable target, `quill`, for macOS 15 and later. It ships two ways from the same sources:

- **Local build**: `bin/package-app.sh` wraps the SwiftPM release binary into an unsandboxed `quill.app`; `quill install` adds the login item.
- **Sandboxed TestFlight build**: `macos/Quilla.xcodeproj` (target `QuillaMac`) compiles `Sources/quill` as a folder reference with its own Info.plist and entitlements. New files under `Sources/quill` are picked up automatically. Features the sandbox cannot support must hide or disable themselves at run time (`MacKeychain.sandboxed`).

| Area | Files under `Sources/quill` | Owns |
|---|---|---|
| Entry and app glue | `Quill.swift` | Commands (`run`, `doctor`, `install`), `AppController`: the one place that starts and stops recordings and wires menu bar, library, dictation and transcription together |
| Audio | `Audio/` | Microphone (`AVAudioEngine`) and system audio (Core Audio process tap) as two CAF tracks; input device listing |
| Recording | `RecordingSession.swift`, `CaptureMarker.swift` | One recording's tracks, pinned policy and `capture.json` marker for interrupted captures |
| Transcription | `Transcription/` | Engines (xAI speech-to-text, local Parakeet), live streaming, the background queue that turns audio into `transcript.json`, Meet speaker names |
| Summaries | `Summarization/` | Prompt, provider clients (xAI, Anthropic), `summary.md` and `summary.json` |
| Dictation | `Dictation/` | Push-to-talk hotkey, streaming dictation, paste |
| Meeting detection | `MeetingDetection/` | Microphone-in-use hint that offers to record |
| Library and reader | `UI/MeetingLibrary.swift`, `UI/LibraryView.swift`, `UI/MeetingReader.swift`, `UI/MeetSpeakerEditor.swift` | Reading meeting folders, search, the window that lists and shows meetings |
| Recording UI | `UI/MenuBarController.swift`, `UI/RecordingPrompt.swift`, `UI/LiveTranscriptPanel.swift`, `UI/MacApplication.swift` | Menu bar item, record prompt, live transcript, app delegate and menus |
| Settings and first run | `UI/SettingsView.swift`, `UI/SettingsWindow.swift`, `SettingsDocument.swift`, `SettingsFile.swift`, `Config.swift`, `MacAccess.swift`, `Doctor.swift`, `Install.swift` | `~/.config/quill/config.json`, Keychain credentials, sandbox folder access, permission checks, login item |
| Library sync | `LibrarySync.swift` | Opt-in upload of finished meetings' text to the user's library |
| Shared | `HTTPClient.swift`, `Notify.swift` | The `URLSession` seam tests replace; user notifications |

### A meeting on disk

Each recording is one folder under the recordings root (default `~/Recordings`). The folder is the database: there is no index and no import. Existing folders must keep working untouched, so new data is always an additive sidecar file.

| File | Written by | Holds |
|---|---|---|
| `mic.caf`, `system.caf` | Audio | The two audio tracks |
| `capture.json` | Recording | Marker while a capture is open, for recovery after an interruption |
| `meta.json` | Recording, transcription | Start time, duration, pinned policies (`transcription_policy`, `summary_destination`, record-only), library ID |
| `transcript.streaming.jsonl`, `transcript.partial.json` | Transcription | Live segments and resumable progress |
| `transcript.json`, `transcript.md` | Transcription | Canonical transcript and its readable rendering |
| `transcript.previous.json` | Transcription | The prior revision kept while a Meet transcript is rebuilt |
| `summary.md`, `summary.json` | Summaries | The summary and its provenance |
| `library-sync.json` | Library sync | Upload state for an enrolled meeting |

Sidecar names reserved for work in progress, one owner each, so features do not collide: `user.json` (user title and pin), `notes.md` (the user's own notes), `insights.json` (AI title and action items), `context.json` (calendar title and participants), `chat.json` (saved Ask conversation). The displayed title is the first present of: user title, calendar title, AI title, then the folder name or time.

### Rules every Mac change keeps

- Recording is never blocked or degraded by an optional feature.
- Nothing acts on an existing meeting automatically. Re-transcribing, summarizing, uploading, moving or rewriting a past meeting is an explicit action on that meeting.
- A recording's pinned policies outlive later settings changes.
- Any new network destination, permission or background behavior is opt in and off by default.
- Transcript, dictation, notes and provider response content are never logged.

## iPhone app

`ios/Core` is a platform-neutral Swift package (`QuillaCore`): the streaming transcription client (`Realtime.swift`), the recorder state machine with replay and checkpoints (`Recorder.swift`), the draft model (`Meeting.swift`) and the library client (`Library.swift`). Its tests run on Linux and macOS. `ios/App` is the SwiftUI shell: microphone capture, Keychain and views. `ios/UITests` checks Keychain setup across launches on a simulator. Audio streams from the phone straight to the transcription provider; only text is stored, as drafts in Application Support, and only text is uploaded to the library.

## Library server

`server/` is one Node 24 Express process with a JSON file store on a single Fly volume.

| File | Owns |
|---|---|
| `src/app.js` | Routes: owner sign-in and reader (`/owner`), recorder API (`/api`), static assets, security headers |
| `src/auth.js` | Owner session, device tokens and agent tokens |
| `src/library.js` | The store, validation and search |
| `src/mcp.js` | Read-only MCP over stateless Streamable HTTP: list, search, get |
| `src/openai.js` | Optional iPhone helpers, disabled without a key |
| `library.html`, `login.html`, `assets/` | The browser reader |

## Checks and delivery

| Change touches | Runs | Where |
|---|---|---|
| `Sources/**`, `Tests/**`, `Package.*`, `macos/**`, the packaging files under `bin/` | **Mac** (`.github/workflows/mac.yml`): one job. App steps build and test `quill` and drive the real AppKit window, Settings and Keychain; distribution steps run the verifier tests, Xcode product discovery, an unsigned archive and the installer rehearsal. Each group runs only when its files changed | one hosted Mac |
| `ios/**` | **iPhone** (`iphone.yml`): core tests on Linux first, then simulator build, unsigned archive, encryption inventory, first launch, optional `ios/render.sh` screenshots and the UI test | Linux, then one hosted Mac |
| `server/**` | **Server** (`server.yml`): locked install, parse check, tests | Linux |
| only `*.md` | nothing | |

Hosted Macs are scarce and arrive unpredictably, so validate on Linux before pushing. When GitHub cancels a Mac job before a runner arrives, `retry.yml` reruns it, up to twice.

```sh
bin/check            # everything this machine can run: server, release tooling, iPhone core, Mac on macOS
bin/check server ios # or name the checks
```

Releases are built by Apple, not by a laptop. A tag starting `quilla-mac-build-` starts an Xcode Cloud archive of `QuillaMac`; `macos/ci_scripts` stamps Apple's build number, then verifies the signed installer and app and inventories their encryption inside that build ([details](macos/README.md#xcode-cloud-hooks)). The iPhone build uploads through the manual, approval-gated `testflight.yml` workflow, which runs the same encryption inventory on the archive before signing. The inventory fails any build whose app reaches beyond operating-system encryption, because the export-compliance answer depends on it. The server deploys to Fly by hand. Nothing deploys on merge.
