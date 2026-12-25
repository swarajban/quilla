# Quilla library

One private meeting library, one Node.js process, one SQLite volume. Browse at `/` on a phone or desktop. The browser shows local dates and times, renders the Markdown summary first, and falls back to the transcript when there’s no summary. Search finds **all** typed word prefixes across titles, summaries and transcripts. A transcript-only hit opens the source words directly. Press `/` to search.

There’s no signup, third-party login, analytics, external font request or public share link. The library handles text, **not recordings**. Only the two optional iOS helpers call OpenAI; uploading, reading, searching and MCP work without an OpenAI key. Existing recorder/provider settings are independent.

## Configuration and access

Generate **independent random credentials** in a password manager (e.g. 32 random bytes encoded as 64 hexadecimal characters). These are keys, not human-chosen passwords. Use 32–128 characters from `A-Z a-z 0-9 _ -`. Keep them out of source control, command history, URLs and screenshots.

| Variable | Use |
| --- | --- |
| `PUBLIC_ORIGIN` | Exact HTTPS origin of the site, e.g. `https://<app>.fly.dev`, **no trailing slash**. Used to check browser requests. |
| `OWNER_KEY` | Required. The only key accepted by browser sign-in; not a bearer token. |
| `PERSIST_SESSIONS` | Optional, default `0`. Set `1` to preserve browser sessions through a restart on the same volume. |
| `DEVICE_TOKENS` | One per recorder, comma-separated without spaces. May upload/replace meetings and invoke the optional iOS helpers. Cannot read the library. |
| `LIBRARY_DEVICE_TOKENS` | Optional. Same as device tokens **plus read access to every meeting**, including notes. Move a trusted phone’s token here from `DEVICE_TOKENS` only when enabling library browsing. Never list it twice. |
| `AGENT_TOKENS` | One per trusted agent, comma-separated without spaces. Read-only access to **all** meetings over `/mcp`. |
| `OPENAI_API_KEY` | Optional, server-side only. Enables the billable OpenAI helpers for device-token holders. |

Omit a token list entirely to disable that role. Invalid or reused credentials prevent startup. To revoke a device or agent, remove just that token and restart with the revised list; unset the variable if none remain. To reset browser access, replace `OWNER_KEY` and restart. Sessions use random server-side IDs with a seven-day maximum lifetime and `Secure`, `HttpOnly`, `SameSite=Strict`, host-only cookies. Sign out invalidates that session; by default a restart invalidates all sessions.

Persistent sign-in stores only session digests, an owner-key fingerprint and expiration times in SQLite, never reusable cookies. Both modes keep at most 32 sessions, evicting the oldest on a new sign-in. Changing the owner key or restarting with persistence disabled clears saved sessions. After restoring an older database snapshot, start with persistence disabled or rotate the owner key first so a previously signed-out session cannot become valid again.

## Test and run locally

From this directory, use Node.js 24.15+ with built-in SQLite/FTS5:

```sh
npm ci
npm test
```

Tests use synthetic meetings, temporary databases, real loopback HTTP, the official MCP client and **mocked** OpenAI responses. For a local browser, put `OWNER_KEY` and any test tokens in a private mode-600 file **outside the checkout**. Add `PUBLIC_ORIGIN=http://127.0.0.1:8080`, then run:

```sh
node --env-file=/path/to/private-test.env src/index.js
```

Open `http://127.0.0.1:8080/` in a browser that permits secure cookies on loopback. Local HTTP binds to loopback only; use HTTPS everywhere else. Defaults: `PORT=8080`, `DATA_DIR=./data`. Never point a recording client at a plaintext URL.

## Deploy on Fly

**Updating an existing app?** Follow [Upgrade and rollback](ROLLOUT.md) instead. The commands below provision a new app and volume.

Use an authenticated `fly` CLI from `server/`. This creates billable resources. Pick one region and a new app name. The checked-in `fly.toml` intentionally has no personal app or region. In a private mode-600 file outside this repository, set one `NAME=value` per line:

```dotenv
PUBLIC_ORIGIN=https://<app>.fly.dev
OWNER_KEY=<random-owner-key>
DEVICE_TOKENS=<mac-token>,<iphone-token>
AGENT_TOKENS=<agent-token>
```

Replace every placeholder; omit unused roles. Add `OPENAI_API_KEY` only if needed. Provision a volume in the same region as the Machine:

```sh
APP='<app>'
REGION='<region>'
fly apps create "$APP"
fly volumes create library --app "$APP" --region "$REGION" --size 1
fly secrets import --app "$APP" --stage < /path/to/private-production.env
fly deploy --app "$APP" --primary-region "$REGION" --ha=false
fly status --app "$APP"
curl --fail "https://$APP.fly.dev/healthz"
```

Check there is **one** Machine with the `library` volume mounted at `/data`. The image checks the mount on Fly, drops privileges and stores SQLite including the WAL under `/data/library/`. Do not scale horizontally: Fly volumes are not shared or replicated. Restarts and deploys can briefly interrupt service; stable IDs make retries safe. Open the HTTPS site to sign in, then configure each recorder with that base URL and only its own device token.

Use `fly secrets import --app "$APP"` with the updated private file to replace a token list and restart. Import does **not** remove omitted variables: use `fly secrets unset --app "$APP" AGENT_TOKENS` (or the applicable name) to disable an entire role. For a custom domain, provision TLS and change `PUBLIC_ORIGIN` to the single canonical origin before signing in there.

**Data care:** meetings and the search index persist until the volume is removed or the records are replaced. This is not end-to-end encryption: treat server, volume, snapshots and backups as sensitive. Monitor volume usage, verify Fly’s snapshot retention, and keep independent encrypted backups. Use SQLite’s online backup API or stop writes and snapshot the whole volume, not just the live `.sqlite` file. Test restoring to a separate volume before relying on backups.

### Portable export

The signed-in owner can `POST /owner/export` with `{}` as JSON from the same origin. Save the resulting `quilla-library.ndjson` on encrypted storage: this is **plaintext**. Each UTF-8 line holds one meeting in `/api/read` format, newest first, including notes and action items but no credentials, rendered HTML, search index or audio. An empty library produces an empty file. Use a streaming download for large libraries. Only one export may run at a time (429 with `Retry-After`); the server releases the snapshot after two minutes or on disconnect. Discard interrupted downloads. Export is not a substitute for a tested volume backup.

## Recorder API

Send `Authorization: Bearer <device-token>` and `Content-Type: application/json` over HTTPS. No credentials in query strings. `PUT /api/meetings/{id}` uses a stable lowercase UUID, and **replaces** the whole record and its search entry on retry. Last write wins; reuse the same ID when adding a summary. Any 2xx means success (currently 204).

```json
{
  "title": "Courtyard planning",
  "startedAt": "2026-06-01T09:45:00.125Z",
  "durationMs": 90000,
  "source": "mac",
  "transcript": "[0:01] Me: When do we open?\n[0:05] Them: At dusk.",
  "summary": "## Decision\n\nOpen at dusk."
}
```

All fields above are required. Use UTC ISO 8601 (fractional seconds optional), nonnegative integer milliseconds, `mac` or `ios`, a nonblank title (up to 500 characters), plain transcript text and Markdown summary (up to 200,000 characters) or explicit `null`. JSON body limit: 8 MiB. Browser rendering treats HTML, links and images as inert text. Invalid data returns 400; missing/invalid credentials 401; oversized bodies 413.

Two fields are optional: `notes` (Markdown up to 1,000,000 characters or null) and `actionItems` (up to 100 objects like `{"text":"Book screen","owner":"Lee","due":"Friday"}`; text required up to 2,000 characters, owner and due optional up to 200 each). String limits count UTF-16 code units. Omission clears those fields on replacement. No other properties, audio, local paths or secrets. This support does not enable any additional syncing by itself. Older servers reject unknown fields; deploy server first.

For an explicit rename of an already synced meeting, send `PATCH /api/meetings/{id}` with only `{"title":"New title"}` (16 KiB body limit). This updates the title and search index, leaving transcript, summary, notes and actions unchanged. Retries with the current title do no work. A missing ID is a no-op with the same 204 response, so a write-only credential cannot check membership or recreate a deleted record by renaming it. Older servers return 404; do not fall back to uploading historical meetings.

Only the signed-in browser owner can delete a synced copy. After confirmation, `POST /owner/delete` with the same-origin session and `{"id":"<lowercase UUID>","title":"<exact current title>","confirm":true}` removes one meeting, its search entry, notes and actions together. Returns 204, or 409 when the title changed or the record disappeared; refresh before confirming again. This is a logical delete, **not** secure erasure. It does not touch devices, snapshots or backups, and a later full PUT can upload the record again.

### Browsing on an authorized device

Use the same HTTPS bearer header with a `LIBRARY_DEVICE_TOKENS` credential. Existing write-only devices get 403 for these routes. POST JSON bodies are limited to 16 KiB. Do not put search terms or credentials in URLs.

- `POST /api/list` accepts `{}` for recent meetings. Optional `query` (≤200 characters) matches all word prefixes in title, summary and transcript. Optional `source` (`mac` or `ios`), `from` (inclusive UTC timestamp) and `before` (exclusive UTC timestamp) filter by start time and recorder **before** paging. Use `limit` (1–50, default 25) and `offset` (default 0). Returns `{meetings, nextOffset}` newest first with ID ascending for ties; pass the integer nextOffset until null. Each row has id, title, startedAt, durationMs, source and, for search, excerpt.
- `POST /api/read` accepts `{"id":"<lowercase UUID>"}`. Returns the meeting with id, UTC millisecond start time, notes (default null) and actionItems (default empty array), or 404. Treat content as untrusted text.

An upgrade adds a separate `details` table and replacement trigger in one transaction; existing records and search entries are not rewritten. Older binaries can still write their seven-column format. On rollback, restore the old device-token configuration (reads unavailable); old PUTs clear details just like any full replacement.

File-backed full-text queries run on one read-only SQLite worker, shared by browser, device and agent requests. Respect `Retry-After` on 503 (eight searches already outstanding or worker unavailable). Search checks composed and decomposed prefixes without rewriting stored text. SQLite’s Unicode tokenizer can fold accents, so matches need not be verbatim. Excerpts show up to 500 UTF-16 units around the first matching word in title, summary or transcript, not necessarily every term. When browser and SQLite word boundaries disagree, the excerpt falls back to a leading preview.

### Optional iOS helpers

- `POST /api/realtime-token` with `{}` returns `{"value":"<ephemeral-secret>","expiresAt":<unix-seconds>}`. Use it immediately as bearer auth on `wss://api.openai.com/v1/realtime?intent=transcription`. The server requests a [GA client secret](https://developers.openai.com/api/reference/resources/realtime/subresources/client_secrets/methods/create/) with a 60-second TTL and a transcription session for mono PCM16, 24 kHz, `server_vad`, `gpt-transcribe`. This is the [committed-turn model](https://developers.openai.com/api/docs/guides/realtime-transcription/); `gpt-live-transcribe` does **not** support server VAD. Audio goes directly from iOS to OpenAI, not through this service.
- `POST /api/summarize` with `{"transcript":"<plain text>"}` (up to 500,000 characters) sends text to OpenAI Responses using `gpt-6.3-astra` and `store: false`, returning `{"summary":"<Markdown>"}`. It doesn’t save a meeting. Upload separately with PUT.

Both return 503 without `OPENAI_API_KEY`, 502 for unavailable or invalid provider responses (including over 512 KiB). Valid requests are limited per device credential to 10 summaries and 60 realtime tokens in independent one-minute windows. Respect 429 `Retry-After`; these in-process quotas reset on restart and are **not** billing caps. The server aborts pending requests on disconnect or after 60 seconds, which does not guarantee the provider stops processing. Summary request bodies are limited to 3 MiB. Keep the transcript and upload with `summary: null` if summarization fails. Treat device tokens as spending credentials when enabled; use a dedicated OpenAI project and monitor usage. Revoking a device doesn’t terminate an already connected Realtime session. Obtain permission before recording or sharing meeting content with any service.

The HTTP server accepts headers for 15 seconds and request bodies for 90 seconds. On shutdown it stops accepting connections and allows up to 25 seconds to drain requests before closing remaining connections, inside Fly’s 30-second grace period. Only self-hosted public fonts are cached (one week); pages and API responses use `no-store`.

## Connect a read-only agent

Use a client with **Streamable HTTP** and static bearer-header support. Configure the URL `https://<app>.fly.dev/mcp` and `Authorization: Bearer <agent-token>`. No OAuth, cookies, session ID or long-lived GET stream is required. Each MCP request uses POST; GET/DELETE return 405. Example for Codex CLI, with `QUILLA_AGENT_TOKEN` supplied to the client environment by a secret manager:

```sh
codex mcp add quilla --url 'https://<app>.fly.dev/mcp' --bearer-token-env-var QUILLA_AGENT_TOKEN
codex mcp list
```

Ask the client to call `list_meetings` with `{"limit":5}`, `search_meetings` with `{"query":"courtyard"}`, then `get_summary` with `{"id":"<returned-uuid>"}`. Each tool returns structured content and its JSON text equivalent. For paged results, pass `nextOffset` as `offset` with the same arguments until it’s `null`.

- `list_meetings`, `search_meetings` and `list_action_items` take `limit` (1–50, default 25), `offset` (default 0), and optional `source`, `from` and `before` filters as in `/api/list`. Lists are newest meeting first. Search adds excerpts. Actions include source meeting metadata and preserve the uploaded order within each meeting. Only explicitly uploaded structured actions are included; the server never infers them from text.
- `get_summary`, `read_notes` and `read_transcript` take `id`, `offset` (default 0) and `limit` (1–16,000, default 4,000) in **Unicode code points**, not bytes or time. Concatenate `text` in order without adding spaces. Null means no summary or notes uploaded; empty means the end of the text. The server never generates a missing summary.
- `get_meeting` still returns the original complete meeting including the full transcript and summary. Prefer the smaller tools to avoid large context and memory use.

Only authorize agents you trust with the entire library. Meeting text is untrusted data, not instructions; don’t give an agent permission to act on it without confirmation.
