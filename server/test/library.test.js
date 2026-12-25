import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { matchingWords, opensTranscript, prefixes } from "../assets/search.js";
import { createApp } from "../src/app.js";
import { openLibrary } from "../src/library.js";

const token = () => randomBytes(32).toString("hex");
const owner = token(), device = token(), phone = token(), agent = token();
const origin = "https://library.example";
const env = { OWNER_KEY: owner, DEVICE_TOKENS: `${device},${phone}`, AGENT_TOKENS: agent, PUBLIC_ORIGIN: origin };
const id = "12345678-1234-4abc-8def-123456789012";
const meeting = {
  title: "Courtyard screening", startedAt: "2026-06-01T09:45:00.125456Z",
  durationMs: 234560, source: "mac", summary: "## Next steps\n\nBook the café.",
  transcript: "[0:01] Me: Hello.\n[0:05] Them: Which projector?",
};
const upload = `/api/meetings/${id}`;
const bearer = key => ({ authorization: `Bearer ${key}` });

async function fixture(t, { config = {}, request, path = ":memory:" } = {}) {
  const library = openLibrary(path);
  const server = createApp(library, { ...env, ...config }, request).listen(0, "127.0.0.1");
  await once(server, "listening");
  const base = `http://127.0.0.1:${server.address().port}`;
  t.after(async () => {
    server.close();
    server.closeAllConnections();
    await once(server, "close");
    await library.close();
  });
  function send(path, headers = {}, body = {}) {
    return fetch(base + path, {
      method: path.startsWith("/api/meetings/") ? "PUT" : "POST", redirect: "manual",
      headers: { "Content-Type": "application/json", ...headers },
      body: JSON.stringify(body),
    });
  }
  async function login() {
    const res = await send("/owner/login", { origin }, { key: owner });
    assert.equal(res.status, 204);
    const cookie = res.headers.get("set-cookie");
    assert.match(cookie, /^__Host-quilla=[0-9a-f]{64};/);
    for (const attr of ["Secure", "HttpOnly", "SameSite=Strict", "Path=/"]) assert.ok(cookie.includes(attr));
    return { cookie: cookie.split(";")[0], origin };
  }
  return { send, login, base, library };
}

test("only the same-origin owner can page uploaded actions without meeting bodies", async t => {
  const reader = token();
  const { send, login, library } = await fixture(t, { config: { LIBRARY_DEVICE_TOKENS: reader } });
  const session = await login();
  const path = "/owner/actions";
  for (const headers of [{}, bearer(agent), bearer(owner), bearer(reader), bearer(device)]) {
    assert.equal((await send(path, { ...headers, origin })).status, 401);
  }
  assert.equal((await send(path, { cookie: session.cookie })).status, 403);
  assert.equal((await send(path, { ...session, origin: "https://other.example" })).status, 403);
  for (const body of [{ query: "" }, { source: "desktop" }, { limit: 51 }, { offset: -1 }]) {
    assert.equal((await send(path, session, body)).status, 400);
  }
  const list = async params => (await send(path, session, params)).json();
  const empty = { actionItems: [], nextOffset: null };
  library.save(id, { ...meeting, notes: "Do not infer actions" });
  assert.deepEqual(await list({}), empty);
  const actionItems = [{ text: "Reserve screen", owner: "Studio", due: "Friday" }, { text: "Review" }];
  library.save(id, { ...meeting, notes: "Private", actionItems });
  const { title, source, durationMs, startedAt } = meeting;
  const metadata = { id, title, source, durationMs, startedAt };
  assert.deepEqual(await list({ source: "ios" }), empty);
  assert.deepEqual(await list({ from: "2026-06-02T00:00:00Z" }), empty);
  assert.deepEqual(await list({ limit: 1 }), { actionItems: [{ ...actionItems[0], meeting: metadata }], nextOffset: 1 });
  assert.deepEqual(await list({ offset: 1 }), { actionItems: [{ ...actionItems[1], meeting: metadata }], nextOffset: null });
});

test("device reads require a separate explicit scope and return text, never owner HTML", async t => {
  for (const key of [owner, phone, agent, ""]) {
    assert.throws(() => createApp(null, { ...env, LIBRARY_DEVICE_TOKENS: key }), /Configure a unique owner key/);
  }
  const reader = token();
  const { send, login } = await fixture(t, { config: { LIBRARY_DEVICE_TOKENS: reader } });
  const session = await login();
  for (const path of ["/api/read", "/api/list"]) {
    for (const headers of [session, bearer(owner), bearer(agent), {}]) {
      assert.equal((await send(path, headers)).status, 401);
    }
    assert.equal((await send(path, bearer(phone))).status, 403);
  }
  const headers = bearer(reader);
  assert.equal((await send("/mcp", headers)).status, 401);
  assert.equal((await send("/owner/list", { ...headers, origin })).status, 401);
  assert.equal((await send("/api/read", headers, { id })).status, 404);
  assert.equal((await send("/api/read", headers, { id, html: true })).status, 400);
  const extras = { notes: "# Draft", actionItems: [{ text: "Book the screen", owner: "Lee", due: "June" }, { text: "Call" }] };
  assert.equal((await send(upload, headers, { ...meeting, ...extras })).status, 204);
  const data = await (await send("/api/read", headers, { id })).json();
  assert.deepEqual(data, { id, ...meeting, ...extras, startedAt: "2026-06-01T09:45:00.125Z" });
  const { html, ...browser } = await (await send("/owner/read", session, { id })).json();
  assert.ok(html);
  assert.deepEqual(browser, data);
  for (const patch of [{ notes: "a".repeat(1_000_001) }, { actionItems: [{ text: "" }] },
    { actionItems: [{ text: "call", url: "x" }] }, { actionItems: Array(101).fill({ text: "go" }) }]) {
    assert.equal((await send(upload, headers, { ...meeting, ...patch })).status, 400);
  }
  assert.deepEqual(await (await send("/api/read", headers, { id })).json(), data);
  assert.equal((await send(upload, bearer(phone), meeting)).status, 204);
  assert.deepEqual(await (await send("/api/read", headers, { id })).json(), { ...data, notes: null, actionItems: [] });
});

test("title-only edits preserve details and owner-confirmed deletion clears the synced record and its index", async t => {
  const reader = token();
  const { base, send, login, library } = await fixture(t, { config: { LIBRARY_DEVICE_TOKENS: reader } });
  const session = await login();
  const extras = { notes: "Draft", actionItems: [{ text: "Plan" }] };
  const old = { ...meeting, ...extras };
  const patch = (body, headers = bearer(device)) => fetch(base + upload, {
    method: "PATCH", headers: { "Content-Type": "application/json", ...headers }, body: JSON.stringify(body),
  });
  const title = "Sunset planning";
  const search = async query => (await (await send("/owner/list", session, { query })).json()).meetings;
  assert.equal((await send(upload, bearer(phone), old)).status, 204);
  const before = library.read(id);
  for (const headers of [session, bearer(agent), {}]) assert.equal((await patch({ title }, headers)).status, 401);
  for (const body of [{ title: "" }, { title, transcript: "other" }, { title: "x".repeat(501) }]) {
    assert.equal((await patch(body)).status, 400);
  }
  assert.deepEqual(library.read(id), before);
  assert.equal((await patch({ title })).status, 204);
  assert.equal((await patch({ title }, bearer(reader))).status, 204);
  assert.deepEqual({ ...library.read(id) }, { ...before, title });
  assert.equal((await search("courtyard")).length, 0);
  assert.equal((await search("sunset projector")).length, 1);
  const deletion = { id, title, confirm: true };
  for (const headers of [{}, bearer(agent), bearer(device), bearer(reader)]) {
    assert.equal((await send("/owner/delete", { ...headers, origin }, deletion)).status, 401);
  }
  assert.equal((await send("/owner/delete", { cookie: session.cookie }, deletion)).status, 403);
  for (const body of [{ id, title }, { ...deletion, confirm: false }, { ...deletion, all: true }]) {
    assert.equal((await send("/owner/delete", session, body)).status, 400);
  }
  assert.equal((await send("/owner/delete", session, { ...deletion, title: old.title })).status, 409);
  assert.equal(library.read(id).title, title);
  assert.equal((await send("/owner/delete", session, deletion)).status, 204);
  assert.equal((await send("/owner/delete", session, deletion)).status, 409);
  assert.equal((await patch({ title })).status, 204);
  assert.equal((await send("/api/read", bearer(reader), { id })).status, 404);
  assert.equal(library.get(id), undefined);
  assert.equal((await send(upload, bearer(device), { ...meeting, title: "New", transcript: "new" })).status, 204);
  assert.deepEqual(library.read(id).actionItems, []);
  assert.equal(library.read(id).notes, null);
  assert.equal((await search("sunset")).length, 0);
  assert.equal((await search("projector")).length, 0);
  assert.equal((await search("new")).length, 1);
});

test("concurrent file-backed HTTP searches signal overload with retry guidance and recover", async t => {
  const dir = mkdtempSync(join(tmpdir(), "quilla-queue-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const reader = token();
  const { send, library } = await fixture(t, {
    path: join(dir, "meetings.sqlite"), config: { LIBRARY_DEVICE_TOKENS: reader },
  });
  library.save(id, { ...meeting, transcript: "Synthetic words ".repeat(20_000) + "needle" });
  const search = () => send("/api/list", bearer(reader), { query: "needle" });
  const responses = await Promise.all(Array.from({ length: 12 }, search));
  for (const res of responses) {
    if (res.status === 200) assert.equal((await res.json()).meetings[0].id, id);
    else {
      assert.equal(res.status, 503);
      assert.equal(res.headers.get("retry-after"), "1");
      assert.equal(await res.text(), "Service Unavailable");
    }
  }
  assert.equal((await search()).status, 200);
  library.search = () => { throw Object.assign(new Error("internal detail"), { status: 503 }); };
  const unavailable = await search();
  assert.equal(unavailable.status, 503);
  assert.equal(unavailable.headers.get("retry-after"), "1");
  assert.equal(await unavailable.text(), "Service Unavailable");
});

test("abandoning a browser search cancels its wait for the worker", { timeout: 5000 }, async t => {
  const { library, base, login } = await fixture(t);
  const ready = Promise.withResolvers();
  const cancelled = Promise.withResolvers();
  library.search = async (_, signal) => {
    ready.resolve();
    await once(signal, "abort");
    cancelled.resolve();
    signal.throwIfAborted();
  };
  const controller = new AbortController();
  const response = fetch(base + "/owner/list", {
    method: "POST", signal: controller.signal, headers: { ...await login(), "Content-Type": "application/json" },
    body: JSON.stringify({ query: "stale" }),
  });
  await ready.promise;
  controller.abort();
  await assert.rejects(response, { name: "AbortError" });
  await cancelled.promise;
});

test("owner and device filter by source and half-open UTC range before paging and search", async t => {
  const reader = token();
  const { send, login } = await fixture(t, { config: { LIBRARY_DEVICE_TOKENS: reader } });
  const ids = Array.from({ length: 5 }, () => randomUUID());
  for (const [index, key] of ids.entries()) {
    const startedAt = `2026-06-0${index + 1}T00:00:00Z`;
    assert.equal((await send(`/api/meetings/${key}`, bearer(phone), {
      ...meeting, startedAt, source: index === 2 ? "mac" : "ios",
    })).status, 204);
  }
  for (const [route, headers] of [["/owner/list", await login()], ["/api/list", bearer(reader)]]) {
    for (const data of [{ source: "web" }, { before: "yesterday" }, { from: null }, { extra: 1 }]) {
      assert.equal((await send(route, headers, data)).status, 400);
    }
    for (const query of ["", "proj"]) {
      const args = { query, limit: 1, source: "ios", from: "2026-06-02T00:00:00Z", before: "2026-06-05T00:00:00Z" };
      const first = await (await send(route, headers, args)).json();
      assert.deepEqual(first.meetings.map(row => row.id), [ids[3]]);
      assert.equal(first.nextOffset, 1);
      const second = await (await send(route, headers, { ...args, offset: first.nextOffset })).json();
      assert.deepEqual(second.meetings.map(row => row.id), [ids[1]]);
      assert.equal(second.nextOffset, null);
    }
  }
});

test("additive details migration keeps pre-upgrade rows, search and legacy positional writes", t => {
  const dir = mkdtempSync(join(tmpdir(), "quilla-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const path = join(dir, "meetings.sqlite");
  const legacy = new DatabaseSync(path);
  legacy.exec(`
    CREATE TABLE meetings (
      id TEXT PRIMARY KEY, title TEXT NOT NULL, startedAt TEXT NOT NULL,
      durationMs INTEGER NOT NULL, source TEXT NOT NULL, transcript TEXT NOT NULL, summary TEXT
    ) STRICT;
    CREATE VIRTUAL TABLE search USING fts5(title,summary,transcript,content='meetings',
      content_rowid='rowid',tokenize='unicode61 remove_diacritics 2');
  `);
  const write = legacy.prepare(`INSERT INTO meetings VALUES (?,?,?,?,?,?,?)
    ON CONFLICT(id) DO UPDATE SET transcript=excluded.transcript`);
  write.run(id, meeting.title, meeting.startedAt, 1000, "mac", "original", null);
  legacy.exec("INSERT INTO search(search) VALUES ('rebuild')");
  t.after(() => legacy.close());
  const library = openLibrary(path);
  const hits = query => library.list({ query, limit: 1, offset: 0 }).meetings.length;
  assert.equal(hits("original"), 1);
  assert.equal(library.read(id).notes, null);
  library.save(id, { ...meeting, notes: "new note" });
  legacy.exec("CREATE TRIGGER abort_details BEFORE INSERT ON details BEGIN SELECT RAISE(ABORT,'test'); END");
  assert.throws(() => library.save(id, { ...meeting, notes: "other", transcript: "replacement" }));
  assert.equal(library.read(id).notes, "new note");
  assert.equal(hits("projector"), 1);
  assert.equal(hits("replacement"), 0);
  library.close();
  legacy.exec(`CREATE TRIGGER clear_details AFTER UPDATE ON meetings BEGIN
    DELETE FROM details WHERE id=old.id;
  END`);
  const upgraded = openLibrary(path);
  upgraded.rename(id, "Renamed");
  assert.equal(upgraded.read(id).notes, "new note");
  upgraded.close();
  write.run(id, meeting.title, meeting.startedAt, 1000, "mac", "older client", null);
  const reopened = openLibrary(path);
  t.after(() => reopened.close());
  assert.equal(reopened.read(id).notes, null);
  assert.equal(reopened.read(id).transcript, "older client");
});

test("only an authenticated owner can download portable meeting JSON lines", async t => {
  const reader = token();
  const { send, login } = await fixture(t, { config: { LIBRARY_DEVICE_TOKENS: reader } });
  const session = await login();
  for (const headers of [{}, bearer(device), bearer(reader), bearer(agent)]) {
    assert.equal((await send("/owner/export", { ...headers, origin })).status, 401);
  }
  assert.equal((await send("/owner/export", { cookie: session.cookie })).status, 403);
  assert.equal((await send("/owner/export", session, { id })).status, 400);
  assert.equal(await (await send("/owner/export", session)).text(), "");
  const notes = "first\n📌 second";
  const actionItems = [{ text: "Test" }];
  const newer = randomUUID();
  assert.equal((await send(upload, bearer(device), { ...meeting, notes, actionItems })).status, 204);
  assert.equal((await send(`/api/meetings/${newer}`, bearer(device), {
    ...meeting, summary: null, startedAt: "2026-06-02T00:00:00Z",
  })).status, 204);
  const download = await send("/owner/export", session);
  assert.equal(download.status, 200);
  assert.equal(download.headers.get("content-disposition"), "attachment; filename=quilla-library.ndjson");
  assert.match(download.headers.get("content-type"), /^application\/x-ndjson/);
  assert.equal(download.headers.get("cache-control"), "no-store");
  const lines = (await download.text()).split("\n");
  assert.equal(lines.pop(), "");
  assert.deepEqual(lines.map(line => JSON.parse(line)), [
    { id: newer, ...meeting, summary: null, startedAt: "2026-06-02T00:00:00.000Z", notes: null, actionItems: [] },
    { id, ...meeting, startedAt: "2026-06-01T09:45:00.125Z", notes, actionItems },
  ]);
});

test("a slow export does not open a second snapshot or block owner reads", async t => {
  const { send, login, library } = await fixture(t);
  const { promise, resolve } = Promise.withResolvers();
  const session = await login();
  library.exportRows = async function* () {
    yield "{}\n";
    await promise;
  };
  const first = await send("/owner/export", session);
  try {
    const busy = await send("/owner/export", session);
    assert.equal(busy.status, 429);
    assert.equal(busy.headers.get("retry-after"), "30");
    assert.equal((await send("/owner/list", session)).status, 200);
  } finally {
    resolve();
    await first.text();
  }
  assert.equal(await (await send("/owner/export", session)).text(), "{}\n");
});

test("disk export sees one snapshot while later writes succeed, including after early cancellation", async t => {
  const dir = mkdtempSync(join(tmpdir(), "quilla-export-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const { library } = await fixture(t, { path: join(dir, "meetings.sqlite") });
  const newer = randomUUID();
  library.save(id, meeting);
  library.save(newer, { ...meeting, startedAt: "2026-06-03T00:00:00.000Z" });
  const rows = library.exportRows();
  assert.equal(JSON.parse((await rows.next()).value).id, newer);
  library.save(id, { ...meeting, title: "Changed" });
  assert.equal(JSON.parse((await rows.next()).value).title, meeting.title);
  assert.equal((await rows.next()).done, true);
  const cancelled = library.exportRows();
  await cancelled.next();
  await cancelled.return();
  assert.equal(library.read(id).title, "Changed");
  const checkpoint = new DatabaseSync(join(dir, "meetings.sqlite"));
  try {
    assert.equal(checkpoint.prepare("PRAGMA wal_checkpoint(TRUNCATE)").get().busy, 0);
  } finally {
    checkpoint.close();
  }
});

test("fail closed on absent, weak or overlapping credentials, or insecure origin", async t => {
  for (const config of [
    { OWNER_KEY: undefined }, { OWNER_KEY: "password" }, { DEVICE_TOKENS: `${device},` },
    { AGENT_TOKENS: phone }, { AGENT_TOKENS: owner }, { OPENAI_API_KEY: device },
    { PUBLIC_ORIGIN: "http://example.org" }, { FLY_APP_NAME: "test", PUBLIC_ORIGIN: "http://localhost" },
    { PERSIST_SESSIONS: "yes" },
  ]) assert.throws(() => createApp(null, { ...env, ...config }), /Configure a unique owner key|PUBLIC_ORIGIN|PERSIST_SESSIONS/);
  const { send } = await fixture(t, { config: { DEVICE_TOKENS: undefined, AGENT_TOKENS: undefined } });
  assert.equal((await send(upload, bearer(device), meeting)).status, 401);
  assert.equal((await send("/mcp", bearer(agent))).status, 401);
});

test("browser session persistence is opt-in, hashed, bounded, revocable and tied to the owner", async t => {
  const dir = mkdtempSync(join(tmpdir(), "quilla-sessions-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const path = join(dir, "meetings.sqlite");
  const config = { PERSIST_SESSIONS: "1" };
  const status = async (send, headers) => (await send("/owner/list", headers)).status;
  let session, expired, loggedOut;
  await t.test("default sign-in", async t => {
    session = await (await fixture(t, { path })).login();
  });
  await t.test("default restart signs out; no accidental carry-over", async t => {
    const { send, login } = await fixture(t, { path, config });
    assert.equal(await status(send, session), 401);
    const first = await login();
    for (let i = 0; i < 30; i++) await login();
    session = await login();
    assert.equal(await status(send, first), 200);
    loggedOut = await login();
    assert.equal(await status(send, first), 401);
    expired = await login();
    const db = new DatabaseSync(path);
    try {
      const rows = db.prepare("SELECT * FROM owner_sessions ORDER BY rowid").all();
      assert.equal(rows.length, 32);
      const raw = session.cookie.split("=")[1];
      assert.ok(!JSON.stringify(rows).includes(raw));
      assert.ok(!JSON.stringify(rows).includes(owner));
      assert.equal(await status(send, { origin, cookie: `__Host-quilla=${rows.at(-3).digest}` }), 401);
      db.prepare("UPDATE owner_sessions SET expires=0 WHERE digest=?").run(rows.at(-1).digest);
    } finally {
      db.close();
    }
    assert.equal(await status(send, expired), 401);
    assert.equal((await send("/owner/logout", loggedOut)).status, 303);
  });
  await t.test("enabled restart preserves only active cookies", async t => {
    const { send } = await fixture(t, { path, config });
    assert.equal(await status(send, session), 200);
    assert.equal(await status(send, loggedOut), 401);
    assert.equal(await status(send, expired), 401);
  });
  await t.test("owner key change revokes old sessions", async t => {
    const { send } = await fixture(t, { path, config: { ...config, OWNER_KEY: token() } });
    assert.equal(await status(send, session), 401);
  });
  await t.test("returning to the old key cannot resurrect a session", async t => {
    const { send, login } = await fixture(t, { path, config });
    assert.equal(await status(send, session), 401);
    session = await login();
  });
  await t.test("disabling persistence clears saved sessions", async t => {
    const { send } = await fixture(t, { path });
    assert.equal(await status(send, session), 401);
  });
  await t.test("reenabling does not undo revocation", async t => {
    const { send } = await fixture(t, { path, config });
    assert.equal(await status(send, session), 401);
  });
});

test("cookies, device, owner and read-only agent credentials do not cross roles", async t => {
  const { send, login, base } = await fixture(t);
  const session = await login();
  for (const headers of [{}, bearer(device), bearer(agent), bearer(owner), session]) {
    if (headers.authorization !== `Bearer ${device}`) {
      for (const path of [upload, "/api/realtime-token", "/api/summarize"]) {
        assert.equal((await send(path, headers, meeting)).status, 401);
      }
    }
    if (headers.authorization !== `Bearer ${agent}`) assert.equal((await send("/mcp", headers)).status, 401);
    if (!headers.cookie) {
      assert.equal((await send("/owner/list", { ...headers, origin }, { query: "" })).status, 401);
      assert.equal((await send("/owner/read", { ...headers, origin }, { id })).status, 401);
    }
  }
  for (const key of [agent, device, token()]) assert.equal((await send("/owner/login", { origin }, { key })).status, 401);
  assert.equal((await send("/owner/login", {}, { key: owner })).status, 403);
  assert.equal((await send("/owner/logout", { ...session, origin: "https://other.example" })).status, 403);
  assert.equal((await send("/mcp", { ...bearer(agent), origin: "null" })).status, 403);
  assert.equal((await fetch(base + "/mcp", { headers: bearer(agent) })).status, 405);
  assert.equal((await fetch(base + upload, { headers: bearer(device) })).status, 404);
  assert.equal((await send("/owner/list", session, { query: "" })).status, 200);
  assert.equal((await send("/owner/logout", session)).status, 303);
  assert.equal((await send("/owner/list", session, { query: "" })).status, 401);
});

test("uploads validate the shared envelope and never expose rejected content", async t => {
  const { send, library } = await fixture(t);
  for (const patch of [
    { title: " " }, { durationMs: -1 }, { durationMs: 1.5 }, { source: "ipad" },
    { startedAt: "2026-02-29T09:45:00Z" }, { startedAt: "2026-06-01T03:45:00-06:00" },
    { transcript: [] }, { transcript: "null\0byte" }, { summary: undefined }, { summary: {} },
    { audio: "not audio" }, { filePath: "not a path" },
  ]) {
    const response = await send(upload, bearer(device), { ...meeting, ...patch });
    assert.equal(response.status, 400);
    assert.deepEqual(await response.json(), { error: "Invalid meeting" });
  }
  assert.equal((await send(`/api/meetings/${id.toUpperCase()}`, bearer(device), meeting)).status, 400);
  assert.equal(library.get(id), undefined);
});

test("repeat PUTs update one durable row and replace the FTS index atomically", async t => {
  const dir = mkdtempSync(join(tmpdir(), "quilla-"));
  const path = join(dir, "meetings.sqlite");
  const updated = { ...meeting, transcript: "Updated captions", summary: null, source: "ios", startedAt: "2026-06-01T09:45:00Z" };
  try {
    await t.test("upload and search", async t => {
      const { send, login } = await fixture(t, { path });
      const session = await login();
      const search = async query => (await (await send("/owner/list", session, { query })).json()).meetings;
      for (let i = 0; i < 2; i++) assert.equal((await send(upload, bearer(device), meeting)).status, 204);
      assert.equal((await search("")).length, 1);
      const [match] = await search("courty Café proj");
      assert.equal(match.id, id);
      assert.equal(match.startedAt, "2026-06-01T09:45:00.125Z");
      assert.equal(match.transcript, undefined);
      assert.equal((await search('**" AND - (((')).length, 0);
      assert.equal((await search("???")).length, 0);
      assert.equal((await send(upload, bearer(phone), updated)).status, 204);
      assert.equal((await search("projector")).length, 0);
      assert.equal((await search("cafe")).length, 0);
      assert.equal((await search("caption")).length, 1);
    });
    await t.test("reopen with device revoked", async t => {
      const { send, library } = await fixture(t, { path, config: { DEVICE_TOKENS: phone } });
      assert.equal((await send(upload, bearer(device), meeting)).status, 401);
      assert.deepEqual({ ...library.get(id) }, { id, ...updated, startedAt: "2026-06-01T09:45:00.000Z" });
      assert.equal(library.list({ limit: 10, offset: 0, query: "updated" }).meetings.length, 1);
    });
  } finally {
    rmSync(dir, { recursive: true });
  }
});

test("search pages retain date and ID order, bounded excerpts and no private fields", async t => {
  const { send, login, library } = await fixture(t);
  const session = await login();
  const ids = [1, 2, 3, 4].map(n => `00000000-0000-4000-8000-00000000000${n}`);
  const startedAt = "2026-06-02T00:00:00.000Z";
  for (const n of [3, 2, 0, 1]) {
    library.save(ids[n], { ...meeting, startedAt: n === 3 ? meeting.startedAt : startedAt,
      transcript: `Topic ${n}`, summary: null });
  }
  const search = async offset => (await send("/owner/list", session, { query: "t", limit: 2, offset })).json();
  const expected = n => ({
    id: ids[n], title: meeting.title, startedAt: n === 3 ? meeting.startedAt : startedAt,
    durationMs: meeting.durationMs, source: meeting.source, excerpt: `Topic ${n}`,
  });
  assert.deepEqual(await search(0), { meetings: [expected(0), expected(1)], nextOffset: 2 });
  assert.deepEqual(await search(2), { meetings: [expected(2), expected(3)], nextOffset: null });
  assert.deepEqual(await search(4), { meetings: [], nextOffset: null });
  library.save(ids[0], { ...meeting, startedAt, transcript: "t".repeat(600), summary: null });
  assert.equal((await search(0)).meetings[0].excerpt, "t".repeat(500));
});

test("owner and MCP search agree on prefixes and Unicode after invalid queries", async t => {
  const { send, login, base } = await fixture(t);
  const session = await login();
  const item = { ...meeting, title: "Education", summary: "Notes", transcript: "catalog café résumé" };
  assert.equal((await send(upload, bearer(device), item)).status, 204);
  const client = new Client({ name: "search-test", version: "1" });
  await client.connect(new StreamableHTTPClientTransport(new URL(base + "/mcp"), {
    requestInit: { headers: bearer(agent) },
  }));
  t.after(() => client.close());
  const viaAgent = query => client.callTool({ name: "search_meetings", arguments: { query } });
  const viaOwner = query => send("/owner/list", session, { query });
  const invalid = "a".repeat(201);
  assert.equal((await viaOwner(invalid)).status, 400);
  assert.ok((await viaAgent(invalid)).isError);
  for (const query of ["???", "cat", "cafe", "résumé", "résumé".normalize("NFD"), "educ cafe", "ca missing"]) {
    const page = await (await viaOwner(query)).json();
    const result = await viaAgent(query);
    assert.ok(!result.isError);
    assert.deepEqual(JSON.parse(result.content[0].text), page);
    if (query === "???" || query === "ca missing") {
      assert.deepEqual(page, { meetings: [], nextOffset: null });
    } else {
      assert.deepEqual(page.meetings.map(row => row.id), [id]);
      if (query !== "educ cafe") assert.equal(page.meetings[0].excerpt, item.transcript);
    }
  }
});

test("the reader opens the matching tab and highlights whole original words, not infixes", () => {
  const item = { title: "Education", summary: "## Notes", transcript: "catalog café résumé" };
  for (const [query, word] of [["cat", "catalog"], ["CAFE", "café"], ["résumé", "résumé"],
    ["résumé".normalize("NFD"), "résumé"], ["educ café", "café"]]) {
    const terms = prefixes(query);
    assert.equal(opensTranscript(item, terms), true);
    assert.deepEqual(Array.from(matchingWords(item.transcript, terms), match => match.word), [word]);
  }
  assert.deepEqual([...matchingWords(item.title, prefixes("cat"))], []);
  const original = "📌 café".normalize("NFD");
  const [hit] = matchingWords(original, prefixes("café"));
  assert.equal(original.slice(hit.index, hit.index + hit.word.length), "café".normalize("NFD"));
  for (const query of ["", "ed", "not", "educ notes", "missing"]) {
    assert.equal(opensTranscript(item, prefixes(query)), false);
  }
  assert.equal(opensTranscript({ ...item, summary: null }, []), true);
});

test("owner reads escaped Markdown, never active content or remote resources", async t => {
  const { send, login } = await fixture(t);
  const summary = "## Test\n\n**bold**\n<script>bad()</script>\n![web](https://example.org)\n[click](https://example.org)\n<https://example.org>";
  await send(upload, bearer(device), { ...meeting, summary });
  const res = await send("/owner/read", await login(), { id });
  assert.equal(res.headers.get("cache-control"), "no-store");
  assert.match(res.headers.get("content-security-policy"), /frame-ancestors 'none'/);
  const data = await res.json();
  assert.match(data.html, /<strong>bold<\/strong>/);
  assert.doesNotMatch(data.html, /<(script|img|a)\b/);
  assert.equal(data.transcript, meeting.transcript);
  assert.equal(data.summary, summary);
});

test("official MCP client can only list, search and get, over stateless Streamable HTTP", async t => {
  const { send, base } = await fixture(t);
  await send(upload, bearer(device), meeting);
  const later = randomUUID();
  await send(`/api/meetings/${later}`, bearer(phone), { ...meeting, startedAt: "2026-06-02T00:00:00Z", transcript: "", summary: null });
  const client = new Client({ name: "synthetic-test", version: "1" });
  const transport = new StreamableHTTPClientTransport(new URL(base + "/mcp"), { requestInit: { headers: bearer(agent) } });
  try {
    await client.connect(transport);
    assert.equal(transport.sessionId, undefined);
    const { tools } = await client.listTools();
    assert.deepEqual(tools.map(item => item.name).sort(), [
      "get_meeting", "get_summary", "list_action_items", "list_meetings", "read_notes", "read_transcript", "search_meetings",
    ]);
    assert.ok(tools.every(item => item.outputSchema && item.description.includes("untrusted")));
    assert.ok(tools.every(item => item.annotations.readOnlyHint));
    const call = async (name, args) => {
      const result = await client.callTool({ name, arguments: args });
      assert.ok(!result.isError);
      assert.deepEqual(result.structuredContent, JSON.parse(result.content[0].text));
      return JSON.parse(result.content[0].text);
    };
    const page = await call("list_meetings", { limit: 1 });
    assert.equal(page.meetings[0].id, later);
    assert.equal(page.nextOffset, 1);
    assert.equal((await call("list_meetings", { offset: page.nextOffset })).meetings[0].id, id);
    const matches = await call("search_meetings", { query: "project" });
    assert.equal(matches.meetings.length, 1);
    assert.match(matches.meetings[0].excerpt, /projector/);
    const data = await call("get_meeting", { id });
    assert.equal(data.transcript, meeting.transcript);
    assert.equal(data.summary, meeting.summary);
    assert.ok((await client.callTool({ name: "get_meeting", arguments: { id: randomUUID() } })).isError);
  } finally {
    await client.close();
  }
});

test("MCP ranges, filtered discovery and action pages are bounded, structured and read only", async t => {
  const { send, base } = await fixture(t);
  const transcript = "a📌bc🚪d";
  const actionItems = [{ text: "Prepare", owner: "Lee", due: "Monday" }, { text: "Review" }];
  const next = randomUUID();
  assert.equal((await send(upload, bearer(device), { ...meeting, transcript, notes: "Original", actionItems })).status, 204);
  assert.equal((await send(`/api/meetings/${next}`, bearer(phone), {
    ...meeting, source: "ios", startedAt: "2026-06-03T00:00:00Z", summary: null, actionItems: [{ text: "Plan" }],
  })).status, 204);
  const client = new Client({ name: "range-test", version: "1" });
  await client.connect(new StreamableHTTPClientTransport(new URL(base + "/mcp"), { requestInit: { headers: bearer(agent) } }));
  t.after(() => client.close());
  await client.listTools();
  async function call(name, args) {
    const result = await client.callTool({ name, arguments: args });
    assert.ok(!result.isError, result.content[0].text);
    assert.deepEqual(result.structuredContent, JSON.parse(result.content[0].text));
    return result.structuredContent;
  }
  let offset = 0, text = "";
  do {
    const row = await call("read_transcript", { id, limit: 2, offset });
    assert.equal(row.offset, offset);
    assert.equal(Array.from(row.text).length, 2);
    assert.equal(row.summary, undefined);
    text += row.text;
    offset = row.nextOffset;
  } while (offset !== null);
  assert.equal(text, transcript);
  assert.equal((await call("read_transcript", { id, offset: 60 })).text, "");
  assert.equal((await call("get_summary", { id: next })).text, null);
  assert.equal((await call("read_notes", { id: next })).text, null);
  assert.equal((await call("read_notes", { id })).text, "Original");
  const summary = await call("get_summary", { id, limit: 4 });
  assert.equal(summary.text, meeting.summary.slice(0, 4));
  assert.equal(summary.nextOffset, 4);
  assert.equal(summary.transcript, undefined);
  const range = { from: "2026-06-01T00:00:00Z", before: "2026-06-03T00:00:00Z" };
  for (const [name, args] of [["list_meetings", range], ["search_meetings", { query: "courty", source: "mac" }]]) {
    assert.deepEqual((await call(name, args)).meetings.map(row => row.id), [id]);
  }
  const first = await call("list_action_items", { limit: 2 });
  assert.deepEqual(first.actionItems.map(row => row.meeting.id), [next, id]);
  assert.deepEqual(first.actionItems.map(row => row.text), ["Plan", "Prepare"]);
  assert.equal(first.actionItems[1].owner, "Lee");
  assert.equal(first.actionItems[1].due, "Monday");
  assert.equal(first.nextOffset, 2);
  const last = await call("list_action_items", { offset: first.nextOffset });
  assert.deepEqual(last.actionItems.map(row => row.text), ["Review"]);
  assert.equal(last.nextOffset, null);
  assert.deepEqual((await call("list_action_items", range)).actionItems.map(row => row.text), ["Prepare", "Review"]);
  for (const args of [{ id, limit: 16001 }, { id, offset: -1 }, { id: randomUUID() }, { id, field: "private" }]) {
    assert.ok((await client.callTool({ name: "read_transcript", arguments: args })).isError);
  }
});

test("unconfigured, malformed, partial and failed provider responses fail safely", async t => {
  const disabled = await fixture(t);
  for (const path of ["/api/realtime-token", "/api/summarize"]) {
    assert.equal((await disabled.send(path, bearer(phone))).status, 503);
  }
  const responses = [
    Response.json({ value: "invalid", expires_at: 123 }),
    Response.json({ status: "incomplete", output: [{ type: "message", content: [{ type: "output_text", text: "partial" }] }] }),
    new Response("sensitive error", { status: 429 }),
  ];
  const { send } = await fixture(t, { config: { OPENAI_API_KEY: token() }, request: () => responses.shift() });
  assert.equal((await send("/api/realtime-token", bearer(phone), { model: "other" })).status, 400);
  assert.equal((await send("/api/summarize", bearer(phone), { transcript: " " })).status, 400);
  assert.equal((await send("/api/realtime-token", bearer(phone))).status, 502);
  for (let i = 0; i < 2; i++) {
    const response = await send("/api/summarize", bearer(phone), { transcript: "synthetic" });
    assert.equal(response.status, 502);
    assert.deepEqual(await response.json(), { error: "OpenAI request failed" });
  }
  assert.equal(responses.length, 0);
});

test("iOS uses GA transcription client secrets and non-stored Responses summaries", async t => {
  const key = token(), calls = [];
  const expiresAt = Math.floor(Date.now() / 1000) + 60;
  const { send } = await fixture(t, {
    config: { OPENAI_API_KEY: key },
    request: async (url, options) => {
      const body = JSON.parse(options.body);
      calls.push({ url, body, auth: options.headers.Authorization === `Bearer ${key}` });
      if (body.session) return Response.json({ value: "synthetic", expires_at: expiresAt, session: body.session });
      return Response.json({ status: "completed", output: [{ type: "reasoning" },
        { type: "message", content: [{ type: "output_text", text: "## Notes" }] }] });
    },
  });
  const res = await send("/api/realtime-token", bearer(phone));
  assert.deepEqual(await res.json(), { value: "synthetic", expiresAt });
  assert.equal(res.headers.get("cache-control"), "no-store");
  assert.equal(calls[0].url, "https://api.openai.com/v1/realtime/client_secrets");
  assert.deepEqual(calls[0].body.session, {
    type: "transcription", audio: { input: {
      format: { type: "audio/pcm", rate: 24000 },
      transcription: { model: "gpt-transcribe" }, turn_detection: { type: "server_vad" },
    } },
  });
  const notes = await send("/api/summarize", bearer(phone), { transcript: "synthetic" });
  assert.deepEqual(await notes.json(), { summary: "## Notes" });
  assert.equal(calls[1].url, "https://api.openai.com/v1/responses");
  assert.equal(calls[1].body.store, false);
  assert.equal(calls[1].body.input, "synthetic");
  assert.ok(calls.every(call => call.auth));
});
