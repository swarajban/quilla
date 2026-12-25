# Quilla for Mac

Quilla records your microphone and Mac audio separately. Take notes during
a call, then search the transcript, play back a moment or ask a question
about what was said. The feather in the menu bar controls the recorder
even when the window is closed.

**Before recording:** get everyone’s consent. System audio includes sounds
from other apps, not just Meet, Zoom or Teams. Reading local meetings needs
no account or API key. Cloud transcription and summaries send data to the
providers you select; library sync is a separate opt-in.

[First meeting](#first-meeting) · [Keyboard shortcuts and playback](#how-to-use) ·
[Ask](#ask) · [Settings](#settings-on-mac) · [Local installation](#install) ·
[iPhone](ios/README.md) · [Architecture and checks](ARCHITECTURE.md)

Forked from [digimata/quill](https://github.com/digimata/quill). The single
Swift executable remains `quill`.

## First meeting

1. In setup, choose where to keep recordings. To read existing meetings,
   select their parent folder. Quilla indexes the files locally; opening a
   folder does not enroll its meetings in sync or send them for processing.
2. Choose how to process **new** meetings. Use **Don’t transcribe** for a first
   sound check. For transcripts, xAI supports live speech; Parakeet runs
   locally in English after its model is downloaded. Summaries use xAI or
   Anthropic. For local processing, choose Parakeet and **No summaries**,
   leave sync off and don’t enable external hooks or assistants.
3. Allow microphone and system audio access. Check **Settings → Diagnostics**
   if recording is unavailable. Press **⌘R**, check the microphone and
   processing choices, then start. Stop after a short sample and play it
   back to check both your voice and the Mac audio before relying on it.

Moving from a local build to the sandboxed app? Quit the old recorder first.
Use **Choose Settings File…** in setup to review what can be imported.
Choose the recordings folder separately; importing preferences does not
move recordings or transfer macOS permissions.

## Settings on Mac

Use **Quilla → Settings…** (⌘,) or **Settings…** under the feather, even
when startup is read-only. Changes stay in the window until **Save Changes**
(⌘S). Close or Cancel to discard them. Save between meetings when dictation,
processing and uploads are idle. Saving doesn’t test a key, start a sync,
download a model, run a hook or move meetings.

- **API Keys** — set, replace or clear xAI and Anthropic keys. Saved values
  aren't displayed. New keys and **Library Sync** device tokens go in macOS
  Keychain; the config stores references under `mac_keychain`. Environment
  overrides still win, then existing file values, then Keychain. Existing
  plaintext entries stay put unless you explicitly clear or replace them.
  A different signing identity or standalone binary may need Keychain approval;
  use the same signed executable for the app, login job and CLI. Older builds
  cannot read the new references.
- **Recording** — choose the same microphone as the menu bar, voice processing,
  meeting detection, recordings root and optional summary mirror. Restart to
  switch recording folders, apply detection changes or recover from a failed
  startup check. At launch Quilla finishes only work it started itself in the
  selected root: transcription, sync retries and summary mirrors for meetings
  this installation recorded or that you sent for processing. It keeps that
  short list in `.quilla-work.json` and never goes through the folder looking
  for more, so meetings from an older version or another Mac are opened
  without being transcribed, uploaded, mirrored or changed.
- **Transcription** and **Summaries** — choose engines, language, key terms,
  streaming, provider, model and instructions. Apply on the next recording.
  New sessions remember whether they were record-only, on-device or cloud.
  Turning transcription back on won't send record-only meetings for processing.
  Resume requires the same transcription mode and summary provider (including
  off); start a new meeting instead to switch. Pending transcription waits
  for the original mode at launch. A recovered transcript is only summarized
  if its original provider is still selected and summaries are still on.
  Missing or unknown summary destinations skip automatic summarization.
  Older sessions without a transcript are never processed on launch, whatever
  the settings say; each one is transcribed only when you ask for that
  meeting and confirm the engine its audio goes to. A meeting pinned to one
  engine or provider is never sent to another, and one recorded with
  transcription or summaries off stays that way. User-configured shell hooks still run after recording, even with
  transcription off.
- **Library Sync** — set an HTTPS destination and a distinct device token.
  To change destinations, replace the token or disable sync and clear it.
  Remove any `QUILL_LIBRARY_TOKEN` override first. See [sync](docs/mac-library-sync.md).
- **Diagnostics** and **About** — check access and storage, or find the
  installed version when reporting a problem.
- **Advanced** — configure right-Option [dictation](#dictation) (restart required) and a
  trusted `on_stop` shell command. Don't put credentials in shell commands.
  macOS grants permissions in System Settings, not in Quilla.

Sandboxed builds use a separate container and app-private Keychain. They
don't automatically migrate credentials or history. Use **Choose…** to grant access to
recordings and notes folders, then restart. App-scoped bookmarks retain
access; choose again if access expires. Global dictation, shell commands
and the CLI login agent aren't supported in this build.

## Config

The local app and CLI share `~/.config/quill/config.json` (except microphone
selection, stored in Mac preferences). Settings updates only edited options;
it refuses invalid JSON, symbolic links and conflicting edits. For manual setup:

### Setting it up — exact steps

1. **Create the file** from the repo's example:
   `mkdir -p ~/.config/quill && cp quill.config.example.json ~/.config/quill/config.json`
   (the example lives in the repo root, next to this README). Every option has
   a sensible default, so a minimal file can omit the keys you don't care about.
2. **Get keys** (only the ones you use):
   - xAI (required for transcription AND for the default summary provider):
     https://console.x.ai → API Keys → create one (`xai-…`).
   - Anthropic (only if you want `"provider": "anthropic"` summaries):
     https://console.anthropic.com → API Keys (`sk-ant-…`).
3. **Paste the keys** into `"api_keys"`. Alternatively export
   `XAI_API_KEY` / `ANTHROPIC_API_KEY` — the environment variables override
   the file (useful in the terminal, but the LaunchAgent only sees the file).
4. **Lock it down:** `chmod 600 ~/.config/quill/config.json` (it holds
   secrets).
5. **Verify:** `quill doctor` — every check should show `✓` except the two
   expected permissions warnings (mic + system audio prompt on first use).

```json
{
  "recordings_dir": "~/Recordings",
  "transcription": {
    "enabled": true, "engine": "xai", "language": "en",
    "key_terms": ["Quill", "Digimata"]
  },
  "summary": { "enabled": true, "provider": "xai", "model": "grok-4.5", "prompt": "" },
  "api_keys": { "xai": "xai-…", "anthropic": "sk-ant-…" },
  "notes_dir": "~/Documents/Obsidian/Meetings",
  "mic_voice_processing": false,
  "dictation": { "enabled": false, "hotkey": "right_option" },
  "on_stop": ""
}
```

The **authoritative, copy-ready example** is `quill.config.example.json` in
the repo root — the JSON above is that file rendered inline.

**Defaults are cloud.** With no config file at all, transcription uses xAI
(audio is uploaded to api.x.ai) and LLM summaries are on; exported
`XAI_API_KEY` / `ANTHROPIC_API_KEY` environment variables are picked up too.
For fully-local operation set `"transcription": { "engine": "parakeet" }` and
`"summary": { "enabled": false }`.

**A file that can't be used is never replaced by those defaults.** If the
config exists but can't be read, isn't a JSON object, or gives a known key the
wrong type (`"enabled": "false"`), Quilla keeps recording and turns
transcription, summaries, sync, dictation and the stop command off —
environment keys included — until it's repaired. Recordings stay in your
`recordings_dir` when that entry itself is sound (a typo elsewhere in the
file), otherwise in the default folder. The library says what is wrong and
where recordings are going until the file is repaired; `quill doctor` and
Settings name the problem, and Settings can keep the file as a backup and
start fresh. A `null` value is the same as leaving the key out.

- `recordings_dir` — where sessions land. Resolution order: `--out` flag >
  config > `~/Recordings`.
- `transcription.enabled` — set `false` to just record.
- `transcription.engine` — `"xai"` (default, cloud) or `"parakeet"` (local).
  The defaults here are the true experience; `parakeet` is a fallback for
  fully-local use (English-only, roughly 20 s of transcription per hour of
  audio, needs a ~600 MB one-time model download) — most people should leave
  it on `xai`.
- `transcription.language` — language hint (`en`, `fr`, …) for xAI's inverse
  text normalization (numbers/currency written out). Only the xai engine reads
  it.
- `transcription.key_terms` — names, jargon, and project codewords passed to
  the xAI STT as `keyterm` hints so they're spelled correctly. Limit: 100
  terms, 50 chars each (clamped with a warning). Parakeet ignores it.
- `transcription.streaming` — live WebSocket transcription while recording
  (default `true`, xai engine only). See Transcription → Streaming.
- `transcription` is skipped entirely when `xai` is selected and no key is
  present; recordings still happen.
- `summary.enabled` — set `false` to skip the LLM summary (default on).
- `summary.provider` — `"xai"` (default) or `"anthropic"`.
- `summary.model` — optional; defaults `grok-4.5` (xai) / `claude-sonnet-5`
  (anthropic).
- `summary.prompt` — optional system-prompt override for the summarizer
  (empty/unset = built-in default). The
  built-in safety clause (the transcript is untrusted data; output must not
  contain URLs/images/HTML) is always appended, and image/embed/link syntax
  is stripped from the model's output before it is written or mirrored to
  `notes_dir` — a custom prompt can't waive either.
- `api_keys` — provider keys. Read from the config file so the LaunchAgent
  works without hand-editing its plist; `XAI_API_KEY` / `ANTHROPIC_API_KEY`
  environment variables override for terminal runs. Keyless runs skip
  transcription/summaries and log why. Keep the file readable only by you:
  `chmod 600 ~/.config/quill/config.json`.
- `library` — [sync new meeting transcripts and summaries](docs/mac-library-sync.md)
  to your HTTPS library. Off by default. No history import or audio upload to the library.
- `notes_dir` — optional folder (usually inside an Obsidian vault) where each
  session's `summary.md` is mirrored, flat, as `quill-summary-<session>.md`
  (the `<session>` name is the timestamp + name, e.g.
  `quill-summary-2026-08-06-1430-team-sync.md`) so time-based search works.
  Transcripts, audio, and JSON stay in the recordings root — the vault gets
  only the distilled note. Unset by default — notes then live next to their
  recordings.
- `meeting_detect` — blink a record dot when another app holds the mic for
  30s while quill is idle (default on).
- `mic_voice_processing` — Apple's echo cancellation on the mic (default off).
  Set `true` when recording meetings through the speakers, so playback doesn't
  bleed into the mic track and get transcribed twice as "me". The trade: while
  the voice unit is live, macOS ducks other playback slightly (`.min` ducking
  is configured, but it can't be zeroed). On headphones there's no echo to
  cancel, so raw capture is the better default.
- `dictation.enabled` — push-to-talk anywhere on the Mac (default off). See
  **Dictation** below; needs Input Monitoring + Accessibility permissions.
- `dictation.hotkey` — only `"right_option"` for now; hold to talk, release
  to paste. The key is consumed (left option still types accents).
- `on_stop` — shell command spawned with the session directory as its
  argument, **after the transcript and summary are written** (or right after
  recording if transcription is disabled). Wire it to whatever comes next:
  filing, indexing.


## Install

For Finder and the Dock, wait for recording and processing to finish, quit
Quilla **between meetings**, then run `bin/package-app.sh` with the `quill-local`
signing identity described below. The script signs and verifies a staged app,
checks the local recorder lock, then atomically replaces `~/Applications/quill.app`
(`com.swarajban.quill`). It rolls back if LaunchServices registration fails.
It doesn't launch Quilla or change your login job. On upgrade, keep the printed
backup until you check startup; remove that hidden backup folder when satisfied.
To revert, quit Quilla while idle, move the new bundle aside and move the saved
`quill.app` back to `~/Applications/` before reopening. Don't run the backup in place.

Open `~/Applications/quill.app` manually **or** run
`~/Applications/quill.app/Contents/MacOS/quill install --launch-at-login`
to request a quiet start now and at login. Repeating this requests a start
without killing a running recorder. To change a loaded job, quit while idle,
run `quill install --uninstall`, then install it again.
Registration is **not** a startup health check. After launch, check that
`launchctl print gui/$(id -u)/com.swarajban.quill` shows the same running PID
across several seconds and `lsof "$(getconf DARWIN_USER_TEMP_DIR)quill.lock"`
shows only that recorder.
Check **Show Quilla** under the feather before relying on it for a meeting.

Alternatively, use the standalone binary:

```sh
cd quill
swift build -c release
sudo cp .build/release/quill /usr/local/bin/quill
quill install --launch-at-login   # optional — runs in the background on login
```

**Signing (recommended if you use dictation).** macOS ties the Input
Monitoring / Accessibility grants to the binary's code identity — an
unsigned binary gets a new identity on every rebuild, so the grants reset
each time. Sign once with a stable certificate and the grants stick:

```sh
codesign --force --sign "quill-local" --identifier com.swarajban.quill .build/release/quill
```

(`quill-local` = any persistent code-signing certificate in your keychain —
Keychain Access → Certificate Assistant → Create a Certificate → Code
Signing, or a developer cert.) Re-run after each build.

**Requires:** macOS 15+ (Core Audio process taps for system audio — no
virtual device, no kernel extension). Apple Silicon recommended for
transcription speed.

## How to use

| To… | Use |
|---|---|
| Open a meeting or run a command | **⌘K** for the palette; **⇧⌘F** to search the library |
| Find a phrase or speaker in a transcript | **⌘F** |
| Start or stop | **⌘R**; **⌥⌘R** starts immediately without the setup panel |
| Pin or unpin the selected meeting | **⇧⌘P** |
| Skip ten seconds during playback | **⌥⌘←** or **⌥⌘→** |
| Copy the summary or transcript | **⇧⌘C**; use **Export** to save Markdown or PDF, or share |
| Reveal the meeting folder | **⇧⌘R** |
| Close or reopen the window without stopping | **⌘W** / **⌘1** |

**During a call.** Choose a name and microphone in the start panel. Use
[separate Meet speakers](#google-meet-speakers-mac-opt-in-per-call) only for
a Google Meet call. Type in the notepad as you listen; Quilla saves your
notes separately from its generated summary. With live transcription on,
use **Follow live** to return to the latest words. Stop from the window or
the feather menu. **⌘Q** stops the recording and quits.

**If you forget to start.** Meeting detection watches for another app using
the mic for 30 seconds. It offers to record, never starts by itself, and
doesn’t need your calendar. If you join muted, the app may not take the mic
until you unmute. The feather menu offers **Show Meeting Prompt** and an
optional **Global Shortcut** to control recording from another app.

**After a call.** Open the meeting to read the summary or transcript.
Use the playback bar to scrub or change speed; playback waits during
recording. Rename the meeting by its title and press Return. The folder
keeps its name. Clear the title to go back to the automatic one.

### Ask

Open **Ask** in the reader. **This meeting** uses that meeting’s transcript,
summary and notes. **All meetings** searches locally and sends matching
excerpts, not the entire library. Check the provider and model shown before
you submit. Ask uses the configured summary provider and respects each
meeting’s saved policy. Including older meetings without a saved policy
requires permission for that provider. Follow citations back to the source
before acting on an answer.

**Clear Conversation** clears the local thread, not data already sent to a
provider. Connecting a separate assistant is optional: see the
[read-only local MCP guide](docs/local-mcp.md) for the unsandboxed build.

### Meeting files

Each session lands in `~/Recordings/` under a 24-hour timestamp folder, with
your name appended when given — `2026-08-06-1430-team-sync` (shown here at
2:30 PM):

| File | Contents |
|---|---|
| `mic.caf` | your side (default input device) |
| `system.caf` | everything the Mac played — the other side of the call |
| `capture.json` | local marker for a new or resumed recording, removed after a clean stop |
| `meta.json` | start/end timestamps, duration, per-track start offsets |
| `user.json` | your title and pin; a custom title takes precedence over calendar context, AI title and folder/time |
| `context.json` | calendar context, when attached |
| `notes.md` | your own notes, with time markers for lines started during recording |
| `chat.json` | saved Ask conversation for this meeting, separate from library-wide questions |
| `transcript.json` | canonical transcript — engine provenance + timed, speaker-tagged segments |
| `transcript.md` | the same transcript rendered for reading |
| `summary.json` | LLM meeting summary — provider provenance + the summary text |
| `summary.md` | the same summary rendered for reading |
| `insights.json` | a short title and the action items, decisions and open questions read out of that summary |
| `summary.error.json` | why the last summary attempt produced none, in a sentence; removed when one succeeds |
| `summary.options.json` | the template chosen for this meeting, when one was |
| `summary.previous.md`, `.json` | the summary a newer one replaced |
| `transcribe.log` | transcription + summary progress/errors for this session |
| `consent.json` | only for a meeting recorded before engines and providers were pinned, or recovered locally: which provider you confirmed its audio or text may go to, and when |

The recordings root itself holds `.quilla-work.json` only while this
installation has unfinished work (a transcript, notes mirror or upload it
started). It is removed when that work is done, and a copy that arrives inside
an archive from another Mac is ignored.

Two tracks on purpose: speech models do better on clean single-source audio,
and mic-vs-system is free two-party diarization — `me` vs `them` with no
speaker-identification model. CAF can preserve audio already written if
Quilla exits mid-meeting, but a partial file may be incomplete or unplayable.

If capture is interrupted or Quilla can’t save the audio or metadata, look for
**Interrupted** in the Mac library and choose **Show local files in Finder**.
For a resumed meeting, the earlier transcript and notes remain available;
the new files have names like `mic.r1.caf` and `system.r1.caf`. Copy the
files before trying to recover them. Quilla won’t resume, process, sync or
run the stop hook for an interrupted folder. This doesn’t undo live audio
already streamed during recording. Older unmarked folders aren’t reclassified.

## Transcription

Automatic after a clean stop when enabled. Two engines behind one protocol; pick with
`transcription.engine` in the config:

| Engine | Where it runs | What it costs | Required |
|---|---|---|---|
| `xai` (default) | **xAI's cloud** (`/v1/stt`, Groq-compatible, word-level timestamps) | ~$0.10/hr of audio | `XAI_API_KEY` |
| `parakeet` | **on-device** — Parakeet TDT 0.6B v2 via [FluidAudio](https://github.com/FluidInference/FluidAudio)'s Core ML port, ~20 s/hr on Apple Silicon | free | just disk (~600 MB first download) |

The cloud engine uploads each track to xAI (tracks are re-encoded to M4A
first — CAF isn't a supported upload container; a 1-hour meeting stays a few
megabytes). `transcript.json` records `"engine": "xai"` / its provenance
either way. With `xai` selected and no key configured, transcription is
skipped and the failure is logged per session — `quill doctor` tells you
before an important meeting.

Each track is transcribed separately, shifted by its start offset so both
share one clock, and merged by timestamp. Jobs run in a serial queue — you can
start a new recording while the last one transcribes. If a required track or
gap repair fails, Quilla logs it in `transcribe.log` and moves on to the next
meeting. Successful batch results stay local in `transcript.partial.json`.
Relaunch with the original engine enabled to retry unfinished work from this
installation. A successful
empty transcription counts as silence, not a failed job. Record-only sessions
aren’t queued.

On Resume, the previous transcript and notes remain available until the added
tracks are complete. A recording revision in `meta.json` distinguishes that
previous version from a finished update. Only the finished revision can
replace the same library meeting. After completion, prior summaries move to
`summary.previous.md` and `summary.previous.json`; if the new summary fails,
the old one isn’t attached to the new transcript. An existing vault note is
replaced only if it still matches the previous generated summary. Edited notes
and notes without a replacement stay in the vault and may describe an earlier
version.

### Streaming (xai engine, default on)

With the `xai` engine, audio also streams live to xAI's WebSocket STT while
the meeting runs — one connection per track, pcm at the track's native rate.
Locked segments land in `transcript.streaming.jsonl` as they're finalized, so
at stop the pipeline mostly merges instead of uploading: the transcript,
summary, and notes appear seconds after you stop, not minutes.

- Accuracy is the same model and the same `keyterm`/`language` hints as batch
  (probed: identical output on identical audio).
- The local recordings stay the source of truth. If a connection drops, quill
  reconnects with backoff and repairs from the last confirmed word through
  the reconnect point in that track’s CAF. If the connection had no timed
  final, repair starts at that connection’s start. If streaming fails
  outright, the whole track falls back to batch.
  For new recordings, a track without a final stream acknowledgment (for
  example, after quitting during stop) also falls back to batch from its CAF.
- Set `"transcription": { "streaming": false }` to disable.

Streaming sessions show a quiet hint after 15 seconds of silence. After
four minutes, Quilla can start a one-minute countdown. Choose **Keep Recording**
to prevent a silence stop for this recording. Silence alone won’t stop capture
while a meeting app still holds the mic. Sleep doesn’t count toward the timer.
A stopped meeting stays **resumable** for 30 minutes —
"Resume last meeting" in the menu appends new tracks to the same folder, and
the transcript/summary are rebuilt over the whole timeline.

### Google Meet speakers (Mac, opt in per call)

1. With xAI transcription enabled, choose **Start recording** and check
   **Google Meet — separate remote speakers**. Get consent first. There’s no
   browser, calendar or account detection. The system track still includes
   **all Mac playback**; use headphones and pause unrelated audio.
2. **Live Transcript** shows locked text without waiting for names. The mic
   stays `me`. On the existing system stream, xAI’s word-level `speaker` IDs
   become `Speaker 1`, `Speaker 2`, etc. Missing IDs stay `Remote`. A new
   connection, resumed leg or batch repair starts fresh; a person may have
   several numbers. Numbers are not identities. No additional audio upload.
3. After stop, choose **Speakers** in the meeting or **Name Meet speakers →
   [recording]** under the feather. Type a name next
   to a quote, expand **Review** to separate a mistaken turn, or leave names
   blank. Unidentified turns are editable individually. Reopen to correct,
   clear or rejoin turns. **Save names** updates `transcript.json`, `transcript.md`
   and the same library meeting if eligible for sync. It doesn’t rerun the
   summary or hooks. Resuming keeps completed turns and their labels.

Optional: if [Meet transcription](https://support.google.com/meet/answer/12849897)
ran and you have access, open that call’s transcript in Google Docs → **File →
Download → Plain text (.txt)**. Choose **Import Meet .txt…** in the editor.
This reads a local UTF-8 export (up to 2 MB) with elapsed `HH:MM:SS` markers
and `Name: spoken words` lines. No OAuth setup. It looks for unique six-word
phrases in at least two entries in order, with a consistent time offset
(allowing five-minute timestamp blocks). This is a heuristic, not a Google
schema guarantee. Short, repeated, conflicting or overlapping speech may have
no suggestion. Check for the wrong call, shared microphones or duplicate
names before clicking **Use**. Only names you choose and save enter the
transcript. The import and its attendee list are not stored or uploaded.

## Summaries

When a transcript is written, quill asks an LLM to summarize it. xAI
(`grok-4.5`) is the default provider; Anthropic (`claude-sonnet-5`) is a
config switch. The summary is written as `summary.md` next to the transcript:
a two-sentence gist, then decisions, action items (with the owner and the
date when one was stated), open questions, and a section for each topic.
It is written only from what was said, in the meeting's language, and uses
the speaker names in the transcript ("You" is the person recording).
Summaries are best-effort: disabling them never affects recording or
transcripts. The reply is streamed, a dropped connection, a busy provider or
a rate limit is retried twice with a pause, and a refusal (a rejected key, an
unknown model, an account out of credit) is not retried. When no summary
could be written, `summary.error.json` says why in one sentence and
`transcribe.log` records the HTTP status and the provider's error code.
Provider error messages are never logged, and a summary the provider cut
off at its output limit says so in its last line.

A recording with next to nothing in it is not sent anywhere. A meeting too
long for one request (roughly four hours of speech) is read in parts and the
parts are combined, which costs one request per part plus one.

**Meeting notes.** With summaries on, the summary provider receives your
transcript and any meeting notes. The summary builds on the points you
wrote down, using the transcript around each timestamp. Long notes are
cut at a line boundary for each request. Quilla never edits `notes.md`
to write a summary.

**Templates.** Set a default in Settings → Summaries or pick another
when starting a meeting. Besides the general summary there are templates for a 1:1,
a standup, an interview, a customer call and a brainstorm. Your own are
plain files in `~/.config/quill/templates/`: an optional first line
`# Name`, an optional `> one line description`, then which sections you
want, in your own words. The grounding rules, the title and the action item
format are added around it. A file named `general.md` replaces the default.

**Writing a new summary for one meeting** (after a failure, or with another
template) is always an explicit action on that meeting. It uses the pinned
provider, or requires per-meeting consent for the provider on older recordings
without a pin. It never re-transcribes and keeps
the summary it replaces as `summary.previous.md` (an older previous one is
kept as `summary.previous-<time>.md`). A recording made with summaries off
or as record-only is never sent.

`insights.json` holds a short title for the meeting and the structured
action items, derived from the summary that was just written with no extra
request. It is written for new summaries only; meetings recorded earlier are
never re-summarized on their own. The exact prompts are pinned in
`Tests/Fixtures/Summaries/`, and `swift test --filter Summary` runs the whole
pipeline against synthetic meetings and a scripted provider, without a key
and without a network. To judge real output with your own key,
`quill summary-eval --sample customer --send` sends one invented sample
meeting (never a recording) and prints what came back; without `--send` it
only prints what would be sent. See [docs/summaries.md](docs/summaries.md).

## Dictation

Push-to-talk anywhere on the Mac: hold **right option**, speak, release —
quill transcribes with the configured engine (`transcription.engine`, xAI
by default) and pastes the text wherever your cursor is. No session folder,
no transcript.json, no summary — dictation is ephemeral by design, and it's
refused while a meeting is recording or being transcribed (the meeting
pipeline always has priority).

While dictation is enabled, right option is **consumed** — left option still
types accents. Two permissions, both checked by `quill doctor`:

- **Input Monitoring** — to see the global hotkey
- **Accessibility** — to consume right option and post the synthetic ⌘V paste

The permission flow is forgiving: macOS prompts on first use, and if you
grant Input Monitoring later from System Settings, quill polls and retries
the hotkey every 10 seconds — no daemon restart needed (and if macOS kills
the process when you toggle the switch, the LaunchAgent's KeepAlive starts
it right back). Paste preflights Accessibility and pops the system prompt
the first time it needs it instead of failing silently.

Paste is clipboard-mediated: your previous clipboard string is restored a
beat after the paste lands (rich content isn't preserved).

## CLI

```sh
quill                        # open the Mac window (^C to quit)
quill run --background       # start without opening the window
quill run --out <dir>        # custom recordings root (default ~/Recordings)
quill doctor                 # check permissions, recordings folder, keys, models
quill install --launch-at-login
quill install --uninstall
```

## Stack

- **Swift** — single SPM executable target
- **Core Audio process tap** (`AudioHardwareCreateProcessTap`, macOS 14.2+) —
  system audio capture via a private aggregate device
- **AVAudioEngine** — mic capture
- **AVAudioFile** — meeting capture in 16-bit linear PCM CAF, then verified lossless compression
- **FluidAudio / Parakeet** — on-device Core ML transcription (optional)
- **xAI STT** (`/v1/stt`) — cloud transcription, default engine
- **URLSession** — xAI STT + LLM summarization; no HTTP SDKs
- **CGEvent tap** — global right-option PTT + synthetic ⌘V paste
- **NSStatusItem** — the whole UI

At 48 kHz, capture uses about 346 MB per hour per channel, or 1.04 GB/hour
for a mono microphone and stereo system audio. Quilla warns at 1 GiB free
and stops at 128 MiB to leave room for saving. After a clean stop, it tries
Apple Lossless one track at a time, with room for one extra track. It keeps
the PCM unless the compressed file is smaller and decodes sample-for-sample
identically. A force quit can leave PCM or a hidden temporary compression
file. Older AAC recordings are not converted. This does not guarantee that
unflushed audio survives power loss.

## Gotchas

- A global tap records *everything* the Mac plays — notification dings,
  music, all of it. Don't play Spotify during meetings (or ask for a
  per-process picker if it bothers you).
- If recordings come out silent, check System Settings → Privacy & Security →
  Screen & System Audio Recording.
- The xAI engine sends each track's audio to xAI (M4A, a few MB/hour). The
  parakeet engine keeps every byte local. Pick per meeting, or switch in
  config.
- Parakeet v2 is English-only; the xAI engine transcribes any supported
  language, with `language` only controlling number/currency formatting.
- The binary embeds its Info.plist (`__TEXT,__info_plist`) so TCC can
  attribute permissions to quill itself when running as a LaunchAgent.
