import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { randomBytes } from "node:crypto";
import { once } from "node:events";
import { cpSync, mkdtempSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import { createApp } from "../src/app.js";
import { openLibrary } from "../src/library.js";

const token = () => randomBytes(32).toString("hex");
const device = token(), second = token();
const env = {
  OWNER_KEY: token(), DEVICE_TOKENS: `${device},${second}`, PUBLIC_ORIGIN: "https://library.example",
  OPENAI_API_KEY: token(),
};

async function start(t, request = () => assert.fail("unexpected provider request")) {
  const library = openLibrary(":memory:");
  const server = createApp(library, env, request).listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(async () => {
    server.close();
    await once(server, "close");
    library.close();
  });
  const base = `http://127.0.0.1:${server.address().port}`;
  const post = (path, body, credential = device, signal) => fetch(base + path, {
    method: "POST", signal, headers: { authorization: `Bearer ${credential}`, "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  return { base, post };
}

test("only public fonts cache; private endpoints use strict browser policies and body limits", async t => {
  const { base, post } = await start(t);
  for (const font of ["newsreader", "dm-sans"]) {
    const res = await fetch(`${base}/assets/${font}.woff2`);
    assert.equal(res.status, 200);
    assert.equal(res.headers.get("cache-control"), "public, max-age=604800");
    await res.arrayBuffer();
  }
  for (const res of [await fetch(base), await post("/api/realtime-token", { extra: "x".repeat(17000) })]) {
    assert.equal(res.headers.get("cache-control"), "no-store");
    assert.equal(res.headers.get("strict-transport-security"), "max-age=31536000");
    assert.equal(res.headers.get("cross-origin-resource-policy"), "same-origin");
    assert.match(res.headers.get("permissions-policy"), /microphone=\(\)/);
    assert.equal(res.status, res.url === `${base}/` ? 200 : 413);
  }
  assert.equal((await post("/api/summarize", { transcript: "x".repeat(3 * 1024 * 1024) })).status, 413);
});

test("a hidden parent directory does not hide explicit pages or expose dotfiles under assets", async t => {
  const dir = mkdtempSync(join(tmpdir(), ".quilla-"));
  t.after(() => rmSync(dir, { recursive: true }));
  for (const name of ["src", "assets", "library.html", "login.html", "package.json"]) {
    cpSync(new URL(`../${name}`, import.meta.url), join(dir, name), { recursive: true });
  }
  symlinkSync(fileURLToPath(new URL("../node_modules", import.meta.url)), join(dir, "node_modules"), "dir");
  writeFileSync(join(dir, "assets", ".private"), "hidden");
  const { createApp } = await import(join(dir, "src/app.js"));
  const library = openLibrary(":memory:");
  const server = createApp(library, env).listen(0, "127.0.0.1");
  await once(server, "listening");
  t.after(async () => {
    server.close();
    await once(server, "close");
    library.close();
  });
  const base = `http://127.0.0.1:${server.address().port}`;
  for (const path of ["/", "/assets/library.js", "/assets/newsreader.woff2", "/assets/dm-sans-license"]) {
    const res = await fetch(base + path);
    assert.equal(res.status, 200, path);
    await res.arrayBuffer();
  }
  assert.equal((await fetch(base + "/assets/.private")).status, 404);
});

test("helper quotas are separate by credential and route, and only count valid requests", async t => {
  let calls = 0;
  const { post } = await start(t, () => {
    calls++;
    return new Response(null, { status: 503 });
  });
  const input = { transcript: "Synthetic" };
  assert.equal((await post("/api/summarize", {})).status, 400);
  for (let i = 0; i < 10; i++) assert.equal((await post("/api/summarize", input)).status, 502);
  const limited = await post("/api/summarize", input);
  assert.equal(limited.status, 429);
  assert.ok(Number(limited.headers.get("retry-after")) > 0);
  assert.equal(calls, 10);
  assert.equal((await post("/api/summarize", input, second)).status, 502);
  assert.equal((await post("/api/realtime-token", {})).status, 502);
  assert.equal(calls, 12);
});

test("an oversized response is cancelled without exposing content", async t => {
  let cancelled = false;
  const { post } = await start(t, () => new Response(new ReadableStream({
    pull(controller) { controller.enqueue(new Uint8Array(128 * 1024)); },
    cancel() { cancelled = true; },
  })));
  const result = await post("/api/summarize", { transcript: "Synthetic" });
  assert.equal(result.status, 502);
  assert.deepEqual(await result.json(), { error: "OpenAI request failed" });
  assert.equal(cancelled, true);
});

test("disconnecting the caller aborts upstream work", { timeout: 5000 }, async t => {
  const started = Promise.withResolvers();
  const cancelled = Promise.withResolvers();
  const { post } = await start(t, async (_, { signal }) => {
    started.resolve();
    await once(signal, "abort");
    cancelled.resolve();
    throw new Error("stopped");
  });
  const controller = new AbortController();
  const result = post("/api/summarize", { transcript: "Synthetic" }, device, controller.signal);
  await started.promise;
  controller.abort();
  await assert.rejects(result, { name: "AbortError" });
  await cancelled.promise;
});

test("the standalone process closes SQLite cleanly on TERM and logs no request details", { timeout: 5000 }, async t => {
  const dir = mkdtempSync(join(tmpdir(), "quilla-stop-"));
  t.after(() => rmSync(dir, { recursive: true }));
  const child = spawn(process.execPath, [fileURLToPath(new URL("../src/index.js", import.meta.url))], {
    env: { DATA_DIR: dir, PORT: "0", PUBLIC_ORIGIN: "http://127.0.0.1", OWNER_KEY: token() },
  });
  t.after(() => { if (child.exitCode === null) child.kill("SIGKILL"); });
  const exit = once(child, "exit");
  const [line] = await once(child.stdout, "data");
  assert.equal(line.toString().trim(), "Quilla library listening");
  child.kill("SIGTERM");
  assert.deepEqual(await exit, [0, null]);
  const reopened = openLibrary(join(dir, "meetings.sqlite"));
  reopened.close();
});
