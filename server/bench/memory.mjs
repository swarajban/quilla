import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomBytes, randomUUID } from "node:crypto";
import { setTimeout as delay } from "node:timers/promises";

const key = () => randomBytes(32).toString("hex");
const env = { PUBLIC_ORIGIN: "https://library.example", OWNER_KEY: key(), DEVICE_TOKENS: key() };
const docker = (...args) => execFileSync("docker", args, { encoding: "utf8", env: { ...process.env, ...env } }).trim();
const name = `quilla-budget-${randomUUID()}`;
const ids = Array.from({ length: 2000 }, () => randomUUID());
const text = "[1:02] Guest: Today the team will review the courtyard plan, test the lights and discuss our next steps.\n";
const length = process.argv.includes("--large") ? 262144 : 131072;
const transcript = text.repeat(Math.ceil(length / text.length)).slice(0, length - 7) + " needle";
const device = { authorization: `Bearer ${env.DEVICE_TOKENS}` };
const host = { origin: env.PUBLIC_ORIGIN };

docker("run", "-d", "--name", name, "--memory=512m", "--memory-swap=512m", "--cpus=1",
  "-p", "127.0.0.1::8080", ...Object.keys(env).flatMap(k => ["-e", k]), "quilla-budget-local");
try {
  const url = `http://${docker("port", name, "8080/tcp")}`;
  const inspect = () => docker("exec", name, "sh", "-ec", `
    grep -E '^(VmRSS|VmHWM|Threads):' /proc/1/status
    grep -E '^(anon|file|kernel) ' /sys/fs/cgroup/memory.stat
    grep -E '^(oom|oom_kill) ' /sys/fs/cgroup/memory.events
    du -sk /data/library
  `);
  for (let i = 0; i < 50; i++) {
    if (await fetch(url + "/healthz").then(r => r.ok, () => false)) break;
    await delay(100);
  }
  const send = (path, headers, body, method = "POST") => fetch(url + path, {
    method, headers: { ...headers, "Content-Type": "application/json" }, body: JSON.stringify(body),
  });
  async function upload(i, revision) {
    const response = await send(`/api/meetings/${ids[i]}`, device, {
      title: `Screening ${i}`, startedAt: new Date(Date.UTC(2026, 0, 1, i)).toISOString(),
      durationMs: 10_800_000, source: "mac", transcript, summary: `## Decisions\n\nRevision ${revision}`,
    }, "PUT");
    assert.equal(response.status, 204);
  }
  const limits = docker("exec", name, "sh", "-c", "head -1 /sys/fs/cgroup/memory.max; head -1 /sys/fs/cgroup/cpu.max");
  assert.match(limits, /^536870912\n100000 100000$/);
  console.log("Transcript bytes:", length, "runtime:", docker("exec", name, "node", "--version"), "limits:", limits);
  const login = await send("/owner/login", host, { key: env.OWNER_KEY });
  assert.equal(login.status, 204);
  const owner = { ...host, cookie: login.headers.get("set-cookie").split(";")[0] };
  console.log("Idle:\n" + inspect());
  for (let i = 0; i < ids.length; i += 4) {
    await Promise.all([0, 1, 2, 3].map(n => upload(i + n, 0)));
  }
  console.log("After seeding:\n" + inspect());
  let running = true, searches = 0, uploads = 0, bytes = 0, rowCount = 0;
  const exported = new Set();
  async function download(response) {
    let partial = "";
    for await (const data of response.body) {
      bytes += data.length;
      const lines = (partial + Buffer.from(data).toString("ascii")).split("\n");
      partial = lines.pop();
      for (const line of lines) {
        const row = JSON.parse(line);
        assert.equal(row.transcript.length, transcript.length);
        assert.equal(row.summary, "## Decisions\n\nRevision 0");
        rowCount++;
        exported.add(row.id);
      }
      await delay(1);
    }
    assert.equal(partial, "");
    running = false;
  }
  async function search(index) {
    while (running) {
      const query = index % 2 ? "t" : "needle";
      const res = await send("/owner/list", owner, { query });
      assert.equal(res.status, 200);
      const page = await res.json();
      assert.equal(page.meetings.length, 25);
      assert.equal(page.nextOffset, 25);
      searches++;
    }
  }
  async function write(index) {
    while (running) {
      await upload(index, ++uploads);
      index = (index + 2) % ids.length;
      await delay(100);
    }
  }
  const start = performance.now();
  const response = await send("/owner/export", owner, {});
  assert.equal(response.status, 200);
  await Promise.all([download(response), ...[0, 1, 2, 3].map(search), write(0), write(1)]);
  assert.equal(rowCount, ids.length);
  assert.ok(ids.every(id => exported.has(id)));
  assert.ok(searches > 4 && uploads > 2);
  console.log({ exported: exported.size, bytes, searches, uploads, seconds: (performance.now() - start) / 1000 });
  const stats = inspect();
  console.log("After concurrent load:\n" + stats);
  assert.match(stats, /oom 0\noom_kill 0/);
  assert.ok(Number(stats.match(/VmHWM:\s+(\d+)/)[1]) < 384 * 1024, "server peak RSS exceeded 384 MiB");
} finally {
  docker("rm", "-f", name);
}
