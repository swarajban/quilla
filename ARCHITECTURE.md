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
    library --> ask["Ask (explicit question)"]
    folder --> local["Local MCP (explicit client)"]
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
  ask -- "permitted text" --> llm
  recorder -- "audio" --> stt
  sync -- "text" --> api
  drafts -- "text" --> api
```

The recorder sends audio to the selected transcription provider, not the library server. Summaries and Ask use the selected summary provider. Library sync is opt-in and sends text, not audio, provider keys or local paths. Manual exports, trusted hooks and [local MCP clients](docs/local-mcp.md) are separate destinations; a client can forward text outside this Mac.

## Mac app

One Swift 6 executable target, `quill`, for macOS 15 and later. It ships two ways from the same sources:

- **Local build**: `bin/package-app.sh` wraps the SwiftPM release binary into an unsandboxed `quill.app`; `quill install` adds the login item.
- **Sandboxed TestFlight build**: `macos/Quilla.xcodeproj` (target `QuillaMac`) compiles `Sources/quill` as a folder reference with its own Info.plist and entitlements. New files under `Sources/quill` are picked up automatically. Features the sandbox cannot support must hide or disable themselves at run time (`MacKeychain.sandboxed`).

| Area | Files under `Sources/quill` | Owns |
|---|---|---|
| Entry and app glue | `Quill.swift` | Commands (`run`, `doctor`, `install`), `AppController`: the one place that starts and stops recordings and wires menu bar, library, dictation and transcription together |
| Audio | `Audio/` | Microphone (`AVAudioEngine`) and system audio (Core Audio process tap) as two CAF tracks; input device listing |
| Recording | `Recording/`, `RecordingSession.swift`, `CaptureMarker.swift`, `MeetingRecovery.swift` | One recording's tracks, status, shortcuts, pinned policy and interruption recovery |
| Notes | `Notes/`, `UI/NotesEditor.swift` | Timestamped user edits, delayed saves and preservation of external edits |
| Ask and policy | `Ask/`, `MeetingPolicy.swift`, `UI/AskPanel.swift` | Eligible meetings, consent, retrieval, provider requests, saved answers and citations |
| Local MCP | `MCP/` | Read-only stdio tools over a selected local folder, separate from the hosted MCP endpoint |
| Transcription | `Transcription/` | Engines (xAI speech-to-text, local Parakeet), live streaming, the background queue that turns audio into `transcript.json`, Meet speaker names |
| Summaries | `Summarization/` | Prompt, provider clients (xAI, Anthropic), `summary.md` and `summary.json` |
| Dictation | `Dictation/` | Push-to-talk hotkey, streaming dictation, paste |
| Meeting detection | `MeetingDetection/` | Microphone-in-use hint that offers to record |
| Library and reader | `Library/`, `UI/MeetingLibrary.swift`, `UI/LibraryView.swift`, `UI/MeetingReader.swift`, `UI/Reader*.swift`, `UI/MeetSpeakerEditor.swift` | Folder listing, cached search, command palette, playback, speaker review and export |
| Recording UI | `UI/MenuBarController.swift`, `UI/RecordingPrompt.swift`, `UI/LiveTranscriptPanel.swift`, `UI/MacApplication.swift` | Menu bar item, record prompt, live transcript, app delegate and menus |
| Settings and first run | `UI/SettingsView.swift`, `UI/SettingsWindow.swift`, `SettingsDocument.swift`, `SettingsFile.swift`, `Config.swift`, `MacAccess.swift`, `Doctor.swift`, `Install.swift` | `~/.config/quill/config.json`, Keychain credentials, sandbox folder access, permission checks, login item |
| Library sync | `LibrarySync.swift` | Opt-in upload of finished meetings' text to the user's library |
| Shared | `HTTPClient.swift`, `Notify.swift` | The `URLSession` seam tests replace; user notifications |

### A meeting on disk

Each recording is one folder under the recordings root (default `~/Recordings` in the local build). The folder is authoritative. `LibraryIndex` stores a rebuildable SQLite full-text cache under the user's caches directory, outside the recordings root. Treat it as private meeting text. Indexing does not rewrite the source files.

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
| `user.json`, `context.json`, `insights.json` | Library, calendar, summaries respectively | Title and pin overrides, event context, generated title and actions |
| `notes.md` | Notes | User-authored notes, not the summary mirror |
| `chat.json` | Ask | This meeting’s conversation; library-wide history lives separately under `ask/library.json` beside the configuration |
| `consent.json` | Meeting policy | Explicit processing permissions for older meetings |

`MeetingTitle` resolves a user rename or name supplied at recording, calendar title, generated title, then folder or time. Sync excludes calendar-derived titles. The root `.quilla-work.json` tracks unfinished work by installation, not a backlog to process from every folder.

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
| `server/**` | **Server** (`server.yml`): locked install, parse check, tests and browser checks | Linux |
| only `*.md` | nothing | |

Mac PRs keep product discovery and the staged rehearsal for app-source changes. The extra direct archive runs for project, package, icon or workflow changes. Master pushes touching Mac sources or tests run app checks and capture PNGs without cancelling the active master run. `retry.yml` retries eligible runnerless capacity cancellations up to twice while the branch head still matches.

```sh
bin/check            # everything this machine can run: server, release tooling, iPhone core, Mac on macOS
bin/check server ios # or name the checks
```

A `quilla-mac-build-` tag starts an Xcode Cloud archive of `QuillaMac`. The hooks run headless Swift tests and probes before stamping Apple's build number, then verify the signed installer, app, profile and encryption inventory ([failure codes](macos/README.md#xcode-cloud-hooks)). The manual, approval-gated iPhone `testflight.yml` workflow inventories the archive before signing. The inventory flags changes for review; it does not make an export-compliance declaration. The server deploys to Fly by hand. Nothing deploys on merge.
