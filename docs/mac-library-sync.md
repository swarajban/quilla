# Sync Mac meetings to your library

Sync is **off by default**. It adds a destination for finished meetings; it
doesn't change the transcription or summary provider, recordings, notes mirror,
or `on_stop` hook. It doesn't import existing recordings or sync dictation.

## Connect

1. Get a device token for this Mac from your library. Use the base URL, **not**
   an `/api` endpoint. Use HTTPS with a trusted certificate and no redirect,
   embedded credentials, query, or fragment.
2. In **Quilla → Settings → Library Sync**, enter the destination and device
   token, then turn on sync. Saving stores the token in Keychain without
   starting an upload. Alternatively, for manual CLI setup, add this section
   to `~/.config/quill/config.json`, substituting your own
   values **only in that local file**. Protect it with `chmod 600 ~/.config/quill/config.json`.

   ```json
   {
     "library": {
       "enabled": true,
       "base_url": "https://library.example.com",
       "device_token": "<device token>"
     }
   }
   ```

   For a terminal run, `QUILL_LIBRARY_TOKEN` overrides `device_token`. A
   LaunchAgent won't normally see your shell's environment; use the private
   config file there. The token is not a transcription provider key.
3. Run `quill doctor`, then restart quill and record a short test meeting.
   Doctor checks configuration and local queue counts, **not** server access.
   After processing, check the meeting in your library or run doctor again.
   Doctor uses the configured recordings root, not a running daemon's `--out`.

## Browse from another Mac

To read without uploading, save the same HTTPS base URL and **this Mac’s own
read-enabled device token** in **Settings → Library Sync**. Leave **Sync new
meetings** off. For a separate library, use its own URL and a new token;
Quilla shows one server at a time and never combines libraries.

Choose **Synced meetings** in the sidebar to request the newest page. Type
in **Search server** and press Return to search titles, summaries and
transcripts. Clear the field and press Return to see recent meetings again.
Select a result to request its transcript and any summary. Refresh to see
changes from another device. Local search never sends its terms to the server.

Browsing is read-only in the app. It uses `POST /api/list` and `POST /api/read`
with JSON bodies and refuses redirects. Closing the sheet discards the results;
they are not imported into recordings, local search, Ask or notes. Changes to
the URL or token require reopening the browser. The local-only `--browse`
launch mode does not offer remote browsing.

On the [server](../server/README.md#browsing-on-an-authorized-device), a
token in `DEVICE_TOKENS` can upload but gets 403 when browsing. Only put
a trusted device’s token in `LIBRARY_DEVICE_TOKENS` **instead**: this grants
access to **every** saved meeting, including any notes and actions, in addition
to upload permission. Never use the browser owner key or share a device token.

## What gets sent

New meetings started and stopped with sync configured for the same destination
get a stable ID in `meta.json`. A background worker sends the title (excluding
calendar-derived titles), UTC start, duration, source `mac`,
speaker- and time-labeled text, and Markdown summary to
`PUT /api/meetings/{id}`. A missing or failed summary is sent as `null`.
No audio, recording paths, logs, or transcript metadata are attached. The
existing transcription and summary providers still follow their own settings.
Renaming a meeting already synced to the configured destination can send a
title-only update. A rename never enrolls an older meeting.

Resume or reprocess an enrolled meeting to update the same ID. Enabling sync
later does not opt old meetings in, even when the transcription queue recovers
them. Set `library.enabled` to `false` and restart to pause uploads; this does
not delete remote copies. Pending uploads only resume for the original base
URL. After turning sync back on, restart Quilla to pick up paused pending
uploads. Resuming a recording while sync is off leaves the extended meeting local.

## Troubleshooting

`library-sync.json` in each enrolled, processed recording folder shows `pending`,
`synced` (any 2xx), or `empty` (no speech to send). Keep the local files until
sync finishes. Failures leave a short reason there and on stderr. Network
failures, HTTP 408, 429 and server errors retry with increasing delays from
30 seconds up to 30 minutes. Other refusals don’t retry on a timer. Only uploads this
installation started are retried at launch; a pending receipt inside a folder
copied from another Mac is left as it is. An interrupted upload may repeat the
same PUT, not create another meeting.

- `HTTP 401` or `403`: check the Mac's device token, including any terminal
  override. Replace the token and restart to retry immediately.
- `HTTP 3xx` or `404`: check the base URL. Redirects are refused to keep
  credentials and meeting text at the configured destination.
- `network error`: check connectivity and the server certificate. Local
  recording and processing continue independently.

## Standalone Mac check

From the repository root on macOS 15+ with Swift 6, run the synthetic
mock-transport checks without launching quill or contacting a service.
The configuration reader links Apple's Security framework; this command
doesn't build on Linux.

```sh
swiftc -swift-version 6 Sources/quill/{Config,MacAccess,CaptureMarker,LibrarySync}.swift \
  Sources/quill/Transcription/Transcript.swift Tests/LibrarySyncTests.swift \
  -o /tmp/quill-library-tests && /tmp/quill-library-tests
```
