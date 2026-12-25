# Quilla for iPhone

A standalone SwiftUI app for transcribing an in-room meeting on iOS 17+. It uses
the iPhone microphone, not call audio, system playback or a keyboard extension.
It needs an internet connection and your own xAI API key. A Quilla HTTPS
library is optional for text sync and summaries. Recording and saving don't
need an OpenAI key or a server upgrade.

**Personal use only:** This client uses the device owner's own credential,
not a developer key shipped in an app or supplied by the library. The
[xAI streaming guide](https://docs.x.ai/developers/model-capabilities/audio/speech-to-text)
instructs client developers to proxy connections through a backend; it does
not document a personal-key exception. This direct option differs from that
guidance to keep room audio off the library server. Review the applicable
provider terms before use. Use a separate, restricted key for this device,
monitor its usage and revoke it at the provider if the device is lost.
Keychain protects storage, not a compromised running device.

## Run it

1. Open `ios/Quilla.xcodeproj` in Xcode 16 or newer. Use the **Quilla** scheme,
   not the root Mac package or the `ios/Package.swift` test harness.
2. For a connected phone, pair and trust it, enable Developer Mode, and select
   your development team. If you don't own `com.swarajban.quilla.ios`, set a
   unique development bundle ID in a local checkout. Changing the bundle ID
   creates a separate install with its own drafts and Keychain settings.
   Xcode's free Personal Team works for short-lived installs. Don't commit
   personal settings. For wireless beta installs see [internal TestFlight](#internal-testflight).
3. Open **Set up Quilla** or **Settings**, enter your own key in **xAI API key**
   and tap **Save**. The secure field never shows the saved value. To rotate,
   enter a replacement; **Remove xAI key** deletes it locally (not at xAI).
   For sync, enter the library's HTTPS base URL (for example,
   `https://library.example.com`, **without** `/api`) and its **device token**,
   never a provider API key. A changed server requires a fresh token.
   Existing library settings and drafts survive an in-place upgrade. The
   library and transcription credentials are separate, device-only Keychain
   items; disconnecting either doesn't delete the other or any meetings.
4. Ask everyone for consent. Tap **Record meeting** and grant microphone access.
   Wait for **Recording** and the timer before speaking. **Pause scroll** lets
   you read earlier turns without pausing recording. Drag down to pause
   scrolling, then tap **Follow live** to return. The microphone meter shows
   input activity, not a guarantee of transcription. Locking the screen or
   switching apps is intended to keep an active recording running.
5. Tap **Stop recording** and let the last words arrive. Review the transcript,
   edit the title and optionally **Generate summary**. **Save to library** sends
   text and metadata, then removes the local draft after success. Returning to
   **Meetings** without saving keeps the draft under **On this iPhone**.
   Search local drafts by title, summary or transcript without contacting
   the server. The Share menu in a draft lets you send just its summary or
   transcript to a destination you choose. Sharing does not remove the draft.
6. Tap **Browse library** to request your saved meetings. Reading requires
   an updated server and a token explicitly enabled for library reads
   (`LIBRARY_DEVICE_TOKENS` instead of `DEVICE_TOKENS`). A write-only token
   still works for saving. Nothing is fetched at launch. Search the server
   by submitting a query or filtering by device. Open a result to read
   available summary, actions, notes and transcript. Find within a section
   works locally; Share sends the entire selected section to the destination
   you choose, not just the matching lines.

## Shortcuts and Action Button

In Shortcuts, add Quilla’s **Record Meeting** action. On a supported iPhone,
assign the shortcut in **Settings → Action Button → Shortcut**. The action
requires an unlocked device and opens Quilla for confirmation. Ask everyone
first, then tap **Start recording** and wait for **Recording**. The shortcut
does not start capture in the background, replace an open draft or interrupt
an active meeting. Without a transcription key it opens setup instead.

## Recovery

- **Reconnecting** means the microphone is still running. After the first
  successful connection, a socket failure or missed heartbeat triggers retries
  after 1, 2, 4, then up to 8 seconds between attempts. No second tap is needed.
  The phone keeps at most 30 seconds of recent unconfirmed PCM in memory for
  replay (1.44 MB at 24 kHz). The oldest audio falls out first. While **Catching
  up**, it streams individual frames in order, paced at roughly twice real time
  until close to live. This may incur additional transcription charges.
- Confirmed text stays in the draft. `[Unconfirmed]` marks the latest interim
  words; the service can replace them as speech continues or on replay. If the
  start of the interim has fallen out of the window, its text stays marked
  rather than being treated as confirmed. Words may be lost or repeated at a
  reconnect boundary: server timestamps are not exact delivery receipts.
- **Stop recording** turns off the mic immediately. A connected stream gets
  about five seconds total to drain queued frames and finish, including across
  a routine session renewal. Stopping offline, during a reconnect or while
  replaying a disconnect backlog discards remaining audio and opens the local
  text immediately. Wait for catch-up before stopping if you need those words.
  There is no on-disk audio, end-of-meeting audio upload or batch STT fallback.
  If no text arrived, there is no offline transcription to recover.
- A microphone interruption stops input and gives a connected stream the
  same bounded finish window to transcribe the last captured speech. The
  review still flags the interruption. An interruption, rejected credentials or app termination requires
  an explicit **Continue recording**. Relaunch never starts the mic. Open the
  text draft under **On this iPhone**; unsummarized drafts can be extended.
  To get a local notification if capture is interrupted or the replay buffer overflows while
  Quilla is in the background, turn on **Recording interruption alerts**
  in Settings and allow alerts. This is off by default and never includes
  the meeting title or transcript. iOS controls delivery, including Focus.
  A failed summary doesn't prevent saving. If a save was interrupted or failed,
  reopen **Sync pending** and tap **Retry save to library**. This retries the
  same ID with the *currently connected* library, never automatically.

## Data flow

- Only the fixed [xAI STT WebSocket](https://docs.x.ai/stt-streaming.ws.json)
  at `wss://api.grok.com/v1/stt` receives the personal key as bearer auth.
  The app requests `grok-voice-transcribe-2.0`, 24 kHz PCM and interim results.
  It activates the audio session while foregrounded, waits for
  `transcript.created` before starting the mic, sends raw mono
  signed PCM16 little-endian binary frames, replaces interim text, and locks
  final chunks and utterances. An online stop sends `audio.done` and allows
  about five seconds for `transcript.done`. The same flush runs at 55 minutes
  of audio before opening the next stream. The active recording keeps its key
  in memory so rotation and reconnect can work while locked. Turn times follow
  captured audio, including dropped frames, and don't identify speakers.
- Library requests use only `Authorization: Bearer <device token>`. Neither
  connection follows redirects. No request to `/api/realtime-token` is needed;
  older builds can continue using their existing service. No audio, xAI key
  or local paths go to the library.
- **Browse library** uses `POST /api/list` with search and pagination in
  the request body and `POST /api/read` for an opened meeting. Results are
  in memory, not copied into local drafts. Closing the library discards its
  browsing state. No credentials or search terms are placed in query strings.
- Only **Generate summary** sends `{transcript}` to `POST /api/summarize`
  for OpenAI processing and expects `{summary}` (Markdown). This optional
  feature requires `OPENAI_API_KEY` on the library server.
  `PUT /api/meetings/{lowercase-uuid}` sends `title`, UTC ISO-8601 `startedAt`,
  `durationMs`, `source: "ios"`, `transcript` and `summary` (string or explicit
  `null`). Any 2xx acknowledges the save. Provider operations may incur charges.
- Text drafts are atomic JSON files in Application Support, excluded from backup,
  with protection until first unlock so active recording can checkpoint while
  locked. The first interim, revisions about once a second while arriving,
  final chunks, disconnects, leaving the foreground and stopping trigger
  checkpoints. Force-quit can lose recent changes and all buffered audio.
  Deleting the app removes local drafts.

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
and independent removal with synthetic library and xAI credentials. The UI test
doesn’t start a recording or contact either service.

## Internal TestFlight

The **iPhone** PR check builds an unsigned generic iPhone Release
archive without Apple credentials. To rehearse from the repo root:

```sh
bash ios/archive.sh "$(mktemp -d)/Quilla.xcarchive" 42
```

That archive isn't installable. The separate [TestFlight workflow](../.github/workflows/testflight.yml)
uses Xcode's automatic cloud signing **at export**, with no registered device,
local distribution certificate, `.p12` or stored profile. It uploads directly
to Apple, never to GitHub artifacts. It cannot submit the build for external
testing or App Store release.

### One-time setup

1. Confirm active Apple Developer Program membership and current agreements.
   Use the explicit `com.swarajban.quilla.ios` bundle ID and its iOS App
   Store Connect record. If absent, [create an iOS record](https://developer.apple.com/help/app-store-connect/create-an-app-record/add-a-new-app/)
   with that ID, a unique name, primary language and SKU.
2. Before adding secrets, protect `master` and create the GitHub Actions
   **environment** `quilla-testflight`. Under **Deployment branches and tags**
   select **Selected branches and tags** and allow only the branch `master`
   (no tags). Require a trusted reviewer and disable admin bypass. For a
   single maintainer, allow them to approve their own dispatches. Review the
   workflow and commit before approving; never approve another workflow.
3. In App Store Connect → Users and Access → Integrations, request API access
   if needed and create a dedicated [Team API key](https://developer.apple.com/documentation/appstoreconnectapi/creating-api-keys-for-app-store-connect-api)
   with provisioning and [cloud distribution signing](https://developer.apple.com/videos/play/wwdc2021/10204/)
   access. Admin has this by default. **Team keys cover every app on the team,
   and Admin is highly privileged.** Get the account owner's approval first;
   if that scope is unacceptable, use Xcode Organizer locally instead.
   Individual API keys don't support provisioning.
4. Set these **environment secrets**, not repository secrets, variables or
   workflow inputs. Never put credentials in chat, source or command arguments.

   | Secret | Value |
   | --- | --- |
   | `QUILLA_TEAM_ID` | 10-character Developer Program membership Team ID |
   | `QUILLA_ASC_ISSUER_ID` | App Store Connect Team Keys issuer UUID |
   | `QUILLA_ASC_KEY_ID` | Key ID for this team key |
   | `QUILLA_ASC_PRIVATE_KEY` | Entire raw `.p8` file, downloaded once |

   From the correct checkout, `gh secret set NAME --env quilla-testflight`
   prompts privately. For the key, use
   `gh secret set QUILLA_ASC_PRIVATE_KEY --env quilla-testflight < /private/path/to/key.p8`.
   Keep the file outside the checkout. No Apple account password, device
   token or runtime API credentials are needed.

### Each build

In **Actions → Quilla internal TestFlight → Run workflow**, select `master`,
type `UPLOAD INTERNAL`, and review the deployment. Use a **new dispatch**,
not a re-run. The workflow checks for stale commits, uses the run number as
the initial build number and lets Xcode raise it at upload if needed. Only
this approved export can provision signing resources and upload. The job
suppresses private export logs; check App Store Connect for processing errors.

After processing, resolve any export compliance questions in App Store
Connect, add the build and your account to an [internal group](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/),
and install via TestFlight on the phone. Builds expire after 90 days.

## Device verification

Physical-device checks before relying on this in a meeting:

- Deny and then allow microphone access. Check Keychain persistence after
  relaunch, readable text at large Dynamic Type and automatic scrolling.
- With permission granted, lock immediately after tapping Record, before
  the initial handshake. Verify the session can start and the timer and
  transcript advance. Do not rely on this until tested on the target device.
- With a permitted test service and synthetic speech, confirm the transcript
  appears while speaking or after pauses. Lock the screen, speak, unlock and
  verify those words. Check the last phrase when stopping mid-turn, and a
  meeting longer than 55 minutes.
- Drop connectivity briefly, then for over 30 seconds. Verify the timer keeps
  advancing, partials remain visible, catch-up resumes and gaps are flagged.
  Stop offline and reopen the same draft. Separately interrupt the microphone
  or force-quit; verify capture stays off until explicitly continued.
- Exercise unavailable summary, failed sync and retry. Confirm a single
  library entry with accurate source, timestamps, line breaks and optional
  summary. Never use private meeting data in test evidence.
