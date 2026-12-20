# Quilla for iPhone

A standalone SwiftUI app for transcribing an in-room meeting on iOS 17+. It uses
the iPhone microphone, not call audio, system playback or a keyboard extension.
It needs an internet connection, a trusted Quilla HTTPS library and an OpenAI
Realtime transcription configuration on that server.

## Run it

1. Open `ios/Quilla.xcodeproj` in Xcode 16 or newer. Use the **Quilla** scheme,
   not the root Mac package or the `ios/Package.swift` test harness.
2. For a physical phone, select your own development team and a unique bundle
   identifier in a local checkout. Don't commit signing or personal settings.
3. Open **Set up Quilla**. Enter the library's HTTPS base URL (for example,
   `https://library.example.com`, **without** `/api`) and a device token issued
   by that server. Never enter an OpenAI key. Both values are stored together in
   the device-only Keychain. To change servers, enter a fresh token. **Disconnect
   library** removes the Keychain item, not local drafts or server data.
4. Ask everyone for consent. Tap **Record meeting** and grant microphone access.
   Wait for **Recording** and the timer before speaking. **Pause scroll** lets
   you read earlier turns without pausing recording. Locking the screen or
   switching apps is intended to keep an active recording running.
5. Tap **Stop recording** and let the last words arrive. Review the transcript,
   edit the title and optionally **Generate summary**. **Save to library** sends
   text and metadata, then removes the local draft after success. Returning to
   **Meetings** without saving keeps the draft under **On this iPhone**.

**Recovery:** An interruption, dropped stream or full audio queue stops capture
and surfaces an error. **Continue recording** adds new turns to an unfinished,
unsummarized draft with the same ID. The app doesn't record offline or keep an
audio file: words not received before a disconnect may be missing. A failed
summary doesn't block transcript-only save. On sync failure, reopen the draft
and retry **Save to library**. The server must upsert the same ID. If settings
change, subsequent actions use the *currently connected* server.

## Data flow

- Device authentication is `Authorization: Bearer <device token>` on library
  requests. Redirects aren't followed. The app sends `{}` to
  `POST /api/realtime-token` and expects `{value, expiresAt}` (Unix seconds).
  Only this ephemeral credential goes to
  `wss://api.openai.com/v1/realtime?intent=transcription`.
- The server must mint the secret with the **transcription** session settings
  already attached: `audio.input.format` = `{"type":"audio/pcm","rate":24000}`,
  `audio.input.turn_detection.type` = `server_vad` and a VAD-compatible
  transcription model such as `gpt-transcribe`. The app checks `session.created`
  before starting the mic. `gpt-live-transcribe` doesn't support server VAD.
- Mic buffers are converted to mono signed PCM16 and sent directly to OpenAI as
  `input_audio_buffer.append` events. The app keeps a bounded in-memory queue.
  It pads the tail with silence for server VAD, waits for pending turns and
  rotates the session at 55 minutes of audio. Turn timestamps refer to recorded
  time, excluding gaps. Single-mic turns are not speaker identification.
- `POST /api/summarize` sends `{transcript}` and expects `{summary}` (Markdown).
  `PUT /api/meetings/{lowercase-uuid}` sends `title`, UTC ISO-8601 `startedAt`,
  `durationMs`, `source: "ios"`, `transcript` and `summary` (string or explicit
  `null`). Any 2xx acknowledges the save. Audio and local paths never go to the
  library. Provider operations may incur charges.
- Text drafts are atomic JSON files in Application Support, excluded from backup,
  with protection until first unlock so active recording can checkpoint while
  locked. Final turns, periodic partials, leaving the foreground and stopping
  trigger checkpoints. Force-quit can lose recent partials. Deleting the app
  removes local drafts.

OpenAI references: [Realtime transcription](https://developers.openai.com/api/docs/guides/realtime-transcription/),
[client secrets](https://developers.openai.com/api/reference/resources/realtime/subresources/client_secrets/methods/create/),
[client events](https://developers.openai.com/api/reference/resources/realtime/client-events/),
[server events](https://developers.openai.com/api/reference/resources/realtime/server-events/).

## Verify

From `ios/`, `swift test` (Swift 6, Linux or macOS) exercises the same core
sources as the app using synthetic text, PCM, a fake mic and socket, a mock HTTP
transport and temporary draft directories. No credentials or network required.

On a Mac with an iOS simulator SDK, use Xcode’s default local simulator
signing. No Apple account or development team is needed. Disabling signing
also removes the simulator Keychain entitlement and breaks setup.

```sh
xcodebuild -project Quilla.xcodeproj -scheme Quilla \
  -destination 'generic/platform=iOS Simulator' build
```

Run **Product → Test** on a fresh iPhone simulator to check setup, relaunch
and disconnect with a synthetic library address and token. The UI test
doesn’t start a recording or contact the library.

Physical-device checks before relying on this in a meeting:

- Deny and then allow microphone access. Check Keychain persistence after
  relaunch, readable text at large Dynamic Type and automatic scrolling.
- With a permitted test service and synthetic speech, confirm the transcript
  appears while speaking or after pauses. Lock the screen, speak, unlock and
  verify those words. Check the last phrase when stopping mid-turn, and a
  meeting longer than 55 minutes.
- Interrupt audio, switch routes and drop connectivity. Verify the mic stops,
  partials remain visible, and recovery after relaunch uses the same draft.
- Exercise unavailable summary, failed sync and retry. Confirm a single
  library entry with accurate source, timestamps, line breaks and optional
  summary. Never use private meeting data in test evidence.
