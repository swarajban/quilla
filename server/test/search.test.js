import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { openLibrary } from "../src/library.js";

function fixture(t) {
  const dir = mkdtempSync(join(tmpdir(), "quilla-search-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const library = openLibrary(join(dir, "library.sqlite"));
  t.after(() => library.close());
  return library;
}

const meeting = {
  title: "Education", source: "mac", durationMs: 1, summary: null,
  startedAt: "2026-01-01T00:00:00.000Z", transcript: "this team tests tools today ".repeat(1600),
};
const args = { query: "t", limit: 25, offset: 0 };

test("dense disk search yields, preserves ordering and reflects later WAL updates", async t => {
  const library = fixture(t);
  const ids = Array.from({ length: 26 }, () => randomUUID()).sort();
  for (const id of ids) library.save(id, meeting);
  const page = library.search(args);
  let settled = false;
  page.then(() => { settled = true; });
  await Promise.resolve();
  assert.equal(settled, false);
  const { meetings, nextOffset } = await page;
  assert.deepEqual(meetings.map(row => row.id), ids.slice(0, 25));
  assert.equal(nextOffset, 25);
  for (const row of meetings) {
    assert.match(row.excerpt, /team/);
    assert.ok(row.excerpt.length <= 500);
    assert.equal(row.transcript, undefined);
  }
  library.save(ids[0], { ...meeting, transcript: "replaced", source: "ios" });
  assert.equal((await library.search(args)).nextOffset, null);
  assert.deepEqual((await library.search({ ...args, query: "repl", source: "ios" })).meetings.map(row => row.id), [ids[0]]);
});

test("late accented hits keep original text and do not split emoji at window edges", async t => {
  const library = fixture(t);
  const transcript = ` ${"📌".repeat(200)} café ${"📌".repeat(300)}`;
  library.save(randomUUID(), { ...meeting, transcript });
  const { meetings: [row] } = await library.search({ ...args, query: "cafe" });
  assert.match(row.excerpt, /^….*café/);
  assert.ok(row.excerpt.isWellFormed());
  assert.ok(row.excerpt.length <= 500);
});

test("worker bounds outstanding work, preserves FIFO replies and accepts another request after draining", async t => {
  const library = fixture(t);
  library.save(randomUUID(), meeting);
  const pending = Array.from({ length: 8 }, (_, i) => library.search({ ...args, query: i % 2 ? "absent" : "team" }));
  await assert.rejects(library.search(args), { status: 503 });
  const pages = await Promise.all(pending);
  assert.deepEqual(pages.map(page => page.meetings.length), [1, 0, 1, 0, 1, 0, 1, 0]);
  assert.equal((await library.search(args)).meetings.length, 1);
});

test("cancelled waiting searches free slots immediately without shifting active replies", async t => {
  const library = fixture(t);
  library.save(randomUUID(), meeting);
  const active = new AbortController();
  const queued = new AbortController();
  const inFlight = library.search(args, active.signal);
  const stale = library.search({ ...args, query: "absent" }, queued.signal);
  const pages = Array.from({ length: 6 }, (_, i) => library.search({ ...args, query: i % 2 ? "team" : "absent" }));
  queued.abort();
  active.abort();
  const replacement = library.search(args);
  await Promise.all([inFlight, stale, library.search(args, queued.signal)].map(p => assert.rejects(p, { name: "AbortError" })));
  assert.deepEqual((await Promise.all(pages)).map(page => page.meetings.length), [0, 1, 0, 1, 0, 1]);
  assert.equal((await replacement).meetings.length, 1);
});

test("a failed queued message does not drop later searches", async t => {
  const library = fixture(t);
  library.save(randomUUID(), meeting);
  const first = library.search(args);
  const invalid = library.search({ ...args, invalid: () => {} });
  const last = library.search({ ...args, query: "absent" });
  await assert.rejects(invalid, { status: 503 });
  assert.equal((await first).meetings.length, 1);
  assert.equal((await last).meetings.length, 0);
});

test("canonical prefix forms find decomposed non-Latin text without rewriting existing documents", async t => {
  const library = fixture(t);
  const id = randomUUID();
  const item = { ...meeting, title: "майка".normalize("NFD"), summary: "καιρός".normalize("NFD"),
    transcript: "각각".normalize("NFD") };
  library.save(id, item);
  for (const field of ["title", "summary", "transcript"]) {
    for (const form of ["NFC", "NFD"]) {
      const query = item[field].normalize(form);
      const { meetings } = await library.search({ ...args, query });
      assert.deepEqual(meetings.map(row => row.excerpt), [item[field]]);
    }
  }
  assert.equal((await library.search({ ...args, query: "май καιρός 각각" })).meetings.length, 1);
  assert.deepEqual({ ...library.get(id) }, { ...item, id });
});

test("SQLite-only word boundaries still return a well-formed preview", async t => {
  const library = fixture(t);
  const id = randomUUID();
  for (const [transcript, query] of [["हिंदी बैठक", "दी"], ["ไทย ประชุม", "ม"], ["বাংলা", "ল"]]) {
    library.save(id, { ...meeting, transcript: transcript.padEnd(499, " ") + "📌" });
    const { meetings: [hit] } = await library.search({ ...args, query });
    assert.equal(hit.excerpt.trim(), transcript);
    assert.ok(hit.excerpt.isWellFormed());
    assert.ok(hit.excerpt.length <= 500);
  }
});
