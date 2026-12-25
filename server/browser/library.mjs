import assert from "node:assert/strict";
import { randomBytes, randomUUID } from "node:crypto";
import { once } from "node:events";
import { createServer } from "node:http";
import test from "node:test";
import { chromium } from "playwright-core";
import { createApp } from "../src/app.js";
import { openLibrary } from "../src/library.js";

const titles = [
  "Autumn collection review", "Studio standup", "Print proofs & paper stock",
  "Gallery walkthrough", "Launch timeline", "Workshop planning",
];
const summary = `## Collection direction

The team settled on **terracotta and natural linen** for the autumn edition. Keep the hand-drawn cover and let the photographs carry the interior spreads.

## Print and production

- Compare two uncoated stocks under daylight before selecting a finish.
- Hold the first run at **400 copies**. Revisit after the opening weekend.
- Move the foldout to the center so the panorama can run uninterrupted.

## Next steps

Send the revised proof to the printer by Thursday. Bring both paper samples to the studio on Friday.`;
const transcript = `[0:03] Me: How did the new proofs look in daylight?
[0:12] Studio: The terracotta is much warmer on the natural stock. I’d keep that for the cover and simplify the inside spreads.
[0:28] Me: Did we settle on a quantity?
[0:35] Studio: Four hundred for opening weekend. We can check in again after the exhibition.
[0:47] Me: Let’s take another look at the foldout before we send anything to print.`;

async function fixture(t, firstTranscript = transcript, firstDetails = {}, device = {}) {
  const library = openLibrary(":memory:");
  const server = createServer().listen(0, "127.0.0.1");
  await once(server, "listening");
  const origin = `http://127.0.0.1:${server.address().port}`;
  const owner = randomBytes(32).toString("hex");
  server.on("request", createApp(library, { OWNER_KEY: owner, PUBLIC_ORIGIN: origin }));
  t.after(() => {
    server.close();
    library.close();
  });
  for (let i = 0; i < 30; i++) {
    library.save(randomUUID(), {
      title: titles[i] ?? `Design critique ${30 - i}`,
      startedAt: new Date(Date.UTC(2026, 9, 14, 15 - 3 * i, 30)).toISOString(),
      durationMs: (38 - i) * 60000, source: i % 2 ? "ios" : "mac",
      summary: i === 1 ? null : summary, transcript: i ? transcript : firstTranscript,
      ...(typeof firstDetails === "function" ? firstDetails(i) : i ? {} : firstDetails),
    });
  }
  const context = await chromium.launchPersistentContext("", {
    executablePath: process.env.CHROME ?? "/usr/bin/google-chrome", timezoneId: "UTC", reducedMotion: "reduce", ...device,
  });
  t.after(() => context.close());
  const page = await context.newPage();
  page.setDefaultTimeout(10000);
  const errors = [];
  page.on("pageerror", error => errors.push(error.name));
  page.on("console", message => {
    if (message.text().includes("Content Security Policy")) errors.push("CSP");
  });
  t.after(() => assert.deepEqual(errors, []));
  await page.goto(origin);
  await page.fill("#key", owner);
  await page.press("#key", "Enter");
  await page.waitForSelector("#results a");
  return page;
}

if (process.env.BENCH) {
  test("open a private link on a delayed connection", async t => {
    const page = await fixture(t);
    await page.click("#results a");
    await page.waitForURL(/#/);
    for (const path of ["list", "read"]) {
      await page.route(`**/owner/${path}`, async route => {
        await new Promise(resolve => setTimeout(resolve, 250));
        await route.continue();
      });
    }
    const times = [];
    for (let i = 0; i < 7; i++) {
      await page.reload();
      await page.waitForFunction(() => !document.querySelector("article").hidden);
      times.push(await page.evaluate(() => Math.round(performance.now())));
    }
    t.diagnostic(`Navigation to visible article (ms): ${times.join(", ")}; median ${times.sort((a, b) => a - b)[3]}`);
  });

  for (const count of [5000, 15000]) {
    test(`open ${count} turns`, async t => {
      const text = Array.from({ length: count }, (_, i) =>
        `[${i}:05] Studio: The ink on the natural stock needs another day to dry before we send the proof.`).join("\n");
      const page = await fixture(t, text);
      const times = [];
      for (let i = 0; i < 7; i++) {
        await page.waitForSelector("#notes");
        times.push(await page.evaluate(() => {
          const start = performance.now();
          document.querySelector("#transcript").click();
          document.querySelector("#words").getBoundingClientRect();
          return Math.round(performance.now() - start);
        }));
        await page.reload();
      }
      t.diagnostic(`${text.length} chars, click to forced layout (ms): ${times.join(", ")}; median ${times.sort((a, b) => a - b)[3]}`);
    });
  }
}

async function render(page, name) {
  await page.evaluate(() => document.fonts.ready);
  assert.equal(await page.evaluate(() => [document.documentElement, ...document.querySelectorAll("main, nav, .toolbar")]
    .every(el => el.scrollWidth <= el.clientWidth + 1)), true);
  for (const colorScheme of ["light", "dark"]) {
    await page.emulateMedia({ colorScheme });
    assert.equal(await page.evaluate(() => getComputedStyle(document.documentElement).backgroundColor),
      colorScheme === "dark" ? "rgb(32, 31, 29)" : "rgb(255, 254, 250)");
    if (process.env.RENDERS) await page.screenshot({ path: `${process.env.RENDERS}/${name}-${colorScheme}.png` });
  }
}

test("home-screen metadata starts at the library, not the current meeting, and uses no offline storage", async t => {
  const page = await fixture(t);
  const client = await page.context().newCDPSession(page);
  await client.send("Page.enable");
  async function checkManifest() {
    const { data, errors } = await client.send("Page.getAppManifest");
    assert.deepEqual(errors, []);
    const installability = await client.send("Page.getInstallabilityErrors");
    assert.deepEqual(installability.installabilityErrors, []);
    const manifest = JSON.parse(data);
    assert.equal(manifest.start_url, "/");
    assert.equal(manifest.id, "/");
    assert.equal(manifest.display, "standalone");
    assert.equal(manifest.name, "Quilla");
    const apple = await page.locator("link[rel=apple-touch-icon]").getAttribute("href");
    const icons = [{ src: apple, sizes: "180x180" }, ...manifest.icons];
    for (const { src, sizes } of icons) {
      const img = await page.request.get(new URL(src, page.url()).href);
      assert.equal(img.headers()["content-type"], "image/png");
      const png = await img.body();
      assert.equal(`${png.readUInt32BE(16)}x${png.readUInt32BE(20)}`, sizes);
    }
    assert.deepEqual(await page.evaluate(async () => [
      (await navigator.serviceWorker.getRegistrations()).length, (await caches.keys()).length,
      localStorage.length, sessionStorage.length,
    ]), [0, 0, 0, 0]);
  }
  await page.click("#results a");
  await page.waitForURL(/#/);
  await checkManifest();
  await page.click("footer button");
  await page.waitForSelector("#key");
  await checkManifest();
  await render(page, "login");
  await page.setViewportSize({ width: 390, height: 844 });
  await render(page, "login-phone");
});

test("desktop: keyboard search, pagination, matching transcript and retry", async t => {
  const page = await fixture(t);
  await page.waitForSelector("#notes");
  await render(page, "desktop");
  await page.click("#more");
  await page.waitForSelector("#results a:focus");
  assert.equal(await page.locator("#results a").count(), 30);
  assert.equal(await page.locator("#results a").nth(25).evaluate(a => a === document.activeElement), true);
  await page.keyboard.press("/");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("Enter");
  await page.waitForSelector("#words");
  assert.equal(await page.textContent("h1"), titles[1]);
  await page.keyboard.press("/");
  await page.fill("#query", "exhib");
  await page.keyboard.press("Enter");
  await page.waitForSelector("#words mark");
  assert.equal(await page.textContent("#words mark"), "exhibition");
  assert.equal(await page.textContent("h1"), titles[0]);
  await page.keyboard.press("Escape");
  await page.waitForSelector("#results a:focus");
  await page.route("**/owner/list", route => route.abort(), { times: 1 });
  await page.fill("#query", "walkthrough");
  await page.route("**/owner/read", route => route.abort(), { times: 1 });
  await page.click("#retry-list");
  await page.click("#retry-read");
  await page.waitForSelector("#notes");
  assert.equal(await page.textContent("h1"), titles[3]);
});

test("keyboard activation enters the reader, including reopening the active row", async t => {
  const page = await fixture(t);
  await page.dispatchEvent("body", "keydown", { key: "/", shiftKey: true });
  await page.waitForSelector("#query:focus");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("ArrowDown");
  const second = page.locator("#results a").nth(1);
  for (let i = 0; i < 2; i++) {
    await page.keyboard.press("Enter");
    await page.waitForSelector("#words");
    assert.equal(await page.evaluate(() => document.activeElement.id), "reader");
    await page.keyboard.press("Tab");
    assert.equal(await page.evaluate(() => document.activeElement.id), "meeting-options");
    await page.keyboard.press("Tab");
    assert.equal(await page.evaluate(() => document.activeElement.id), "transcript");
    await page.keyboard.press("Escape");
    assert.equal(await second.evaluate(row => row === document.activeElement), true);
  }
});

test("links open independently of the list and survive list retries and resizing", async t => {
  const page = await fixture(t);
  await page.locator("#results a").nth(2).click();
  await page.waitForURL(/#/);
  await page.locator("h1", { hasText: titles[2] }).waitFor();
  const list = Promise.withResolvers();
  const read = Promise.withResolvers();
  let reads = 0;
  await page.route("**/owner/list", async route => {
    await list.promise;
    await route.abort();
  }, { times: 1 });
  await page.route("**/owner/read", async route => {
    reads++;
    await read.promise;
    await route.continue();
  });
  await page.reload();
  await page.waitForSelector('#reader[aria-busy="true"]');
  await render(page, "opening");
  read.resolve();
  await page.waitForSelector("#notes");
  assert.equal(await page.textContent("h1"), titles[2]);
  await page.click("#transcript");
  list.resolve();
  await page.click("#retry-list");
  await page.waitForSelector('#results [aria-current="true"]');
  assert.equal(await page.textContent('#results [aria-current="true"] strong'), titles[2]);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForSelector(".back");
  await render(page, "resized");
  assert.equal(await page.isVisible("#words"), true);
  assert.equal(reads, 1);
});

test("search overload honors Retry-After and defers only the latest query", async t => {
  const page = await fixture(t);
  const sent = [];
  let busy;
  await page.route("**/owner/list", route => {
    sent.push(route.request().postDataJSON().query);
    if (sent.length > 1) return route.continue();
    busy = performance.now();
    return route.fulfill({ status: 503, headers: { "Retry-After": "1" } });
  });
  await page.fill("#query", "paper");
  await page.getByText("Library busy. Try again shortly.").waitFor();
  await page.click("#retry-list");
  await page.fill("#query", "walkthrough");
  await page.waitForSelector("#results a");
  assert.ok(performance.now() - busy >= 950);
  assert.deepEqual(sent, ["paper", "walkthrough"]);
  assert.equal(await page.textContent("#results strong"), titles[3]);
});

test("a link to a removed meeting explains the missing copy and keeps the library reachable", async t => {
  const page = await fixture(t);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.goto(`${page.url()}#${randomUUID()}`);
  await page.getByText("This meeting is no longer in your library.").waitFor();
  assert.equal(await page.isVisible("#retry-read"), false);
  await page.click(".back");
  await page.waitForSelector("#results a");
});

test("find phrases locally across transcript parts, wrap and clear without changing the library query", async t => {
  const lines = Array.from({ length: 550 }, (_, i) =>
    `[${Math.floor(i / 60)}:${String(i % 60).padStart(2, "0")}] Studio: We have a few more proofs to check.`);
  lines[41] = "[0:41] Studio: Shall we try the linen cover on this proof?";
  lines[447] = "[7:27] Me: The Linen Cover looks best with a narrow spine.";
  lines[448] = "[7:28] Studio: Right, the binding sits flat that way.";
  const page = await fixture(t, lines.join("\n"));
  await page.fill("#query", "linen");
  await page.waitForSelector("#notes mark");
  const opened = page.waitForResponse(response => response.url().endsWith("/owner/read"));
  await page.click("#results a");
  await page.waitForURL(/#/);
  await opened;
  await page.click("#transcript");
  await page.waitForSelector(".passages");
  const requests = [];
  page.on("request", request => requests.push(request.method()));
  const find = page.getByRole("searchbox", { name: "Find in transcript" });
  await find.fill("linen cover");
  await page.getByText("1 / 2", { exact: true }).waitFor();
  await find.press("Enter");
  await page.getByText("2 / 2", { exact: true }).waitFor();
  assert.equal(await page.textContent(".passages mark.active"), "Linen Cover");
  assert.equal(await page.textContent(".parts span"), "3 / 3");
  await render(page, "find");
  await page.setViewportSize({ width: 390, height: 844 });
  await find.press("Shift+Enter");
  await page.getByRole("button", { name: "Previous match" }).click();
  assert.equal(await page.textContent(".parts span"), "3 / 3");
  await render(page, "find-phone");
  await page.getByRole("button", { name: "Next match" }).click();
  assert.equal(await page.textContent(".parts span"), "1 / 3");
  await find.fill("Studio");
  await find.press("Enter");
  await page.waitForSelector(".turn strong mark.active");
  await find.fill("no/such-term");
  await page.getByText("No matches", { exact: true }).waitFor();
  await find.press("Escape");
  assert.equal(await find.inputValue(), "");
  assert.equal(await page.inputValue("#query"), "linen");
  assert.deepEqual(requests, []);
});

test("short result previews and the opened reader both show late hits", async t => {
  const text = `[0:03] Me: A new collection.\n${"[0:12] Studio: Collection. ".repeat(510)}\n[9:56] Me: Confirm the bindery reservation.`;
  const page = await fixture(t, text, {
    summary: `## Collection direction\n\n${"The first print run is on hold. ".repeat(10)}Review the **terracotta** cover at noon.`,
  });
  await page.fill("#query", "terracotta");
  await page.waitForSelector("#results p mark");
  const visible = await page.locator("#results p").first().evaluate(node => {
    const match = node.querySelector("mark").getBoundingClientRect();
    const preview = node.getBoundingClientRect();
    return match.top >= preview.top && match.bottom <= preview.bottom + 1;
  });
  assert.ok(visible);
  assert.doesNotMatch(await page.textContent("#results p"), /##|\*\*/);
  await render(page, "snippet");
  await page.setViewportSize({ width: 390, height: 844 });
  await render(page, "snippet-phone");
  await page.fill("#query", "collection bindery");
  await page.waitForSelector("#results a");
  await page.click("#results a");
  await page.waitForSelector("#words mark");
  const hit = page.locator("#words mark", { hasText: "bindery" });
  assert.ok((await hit.boundingBox()).y < 780);
  assert.equal(await page.locator("#words mark").count(), 501);
});

test("phone: sticky return path, restored focus and compact controls", async t => {
  const page = await fixture(t);
  await page.setViewportSize({ width: 390, height: 844 });
  await render(page, "phone-list");
  await page.click("#results a");
  await page.waitForSelector("#notes");
  await render(page, "phone");
  await page.setViewportSize({ width: 320, height: 568 });
  await page.evaluate(() => document.querySelector("main").scrollTop = 500);
  assert.equal((await page.locator(".back").boundingBox()).y, 0);
  await page.click("#transcript");
  await page.waitForSelector("#words");
  await render(page, "compact");
  await page.click(".back");
  await page.waitForSelector("#results a:focus");
});

test("touch layouts expose one main landmark, named actions and result counts across rotation", async t => {
  const page = await fixture(t, transcript, {}, {
    isMobile: true, hasTouch: true, deviceScaleFactor: 2, viewport: { width: 320, height: 568 },
  });
  const main = page.getByRole("main");
  assert.equal(await main.getAttribute("aria-label"), "Meeting library");
  assert.equal(await page.getByRole("heading", { level: 1 }).innerText(), "Meeting library");
  assert.equal(await page.textContent("#result-count"), "25 meetings shown. More available.");
  await render(page, "touch-list");
  await page.tap("#results a");
  await page.waitForSelector("#notes");
  assert.equal(await main.getAttribute("aria-label"), "Meeting reader");
  await page.getByRole("button", { name: "Copy summary" }).waitFor();
  await page.tap("#transcript");
  const copy = page.getByRole("button", { name: "Copy transcript" });
  assert.ok((await copy.boundingBox()).width >= 44);
  await render(page, "touch-reader");
  await page.setViewportSize({ width: 844, height: 390 });
  await page.getByRole("complementary", { name: "Meeting library" }).waitFor();
  assert.equal(await main.count(), 1);
  assert.equal(await page.locator("#query").evaluate(input => getComputedStyle(input).fontSize), "16px");
  assert.equal(await page.isVisible("kbd"), false);
  assert.ok((await page.locator(".turn p").first().boundingBox()).y < 350);
  await render(page, "landscape");
  await page.setViewportSize({ width: 320, height: 568 });
  await page.tap(".back");
  await page.tap("#more");
  await page.locator("#result-count", { hasText: "30 meetings shown" }).waitFor();
  assert.equal(await main.getAttribute("aria-label"), "Meeting library");
  await page.route("**/assets/library.css", async route => {
    const response = await route.fetch();
    await route.fulfill({ response, body: `${await response.text()}\nhtml { text-size-adjust: 200%; }` });
  });
  await page.reload();
  await page.waitForSelector("#results a");
  assert.equal(await page.evaluate(() => getComputedStyle(document.body).fontSize), "32px");
  await render(page, "touch-large");
});

test("read and copy only uploaded actions and notes, independently of the summary", async t => {
  const page = await fixture(t, transcript, {
    actionItems: [
      { text: "Send the revised proof to the printer.", owner: "You", due: "Thursday" },
      { text: "Bring both paper samples to the studio.", owner: "Studio", due: "Friday" },
      { text: "Confirm the foldout dimensions." },
    ],
    notes: "Look at the linen stock again. <!-- 0:05 -->\nCheck the margin on page 16.",
  });
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"]);
  await page.locator("summary", { hasText: "Action items" }).click();
  await page.getByText("Notes", { exact: true }).click();
  await render(page, "details");
  await page.getByText("Copy action items").click();
  await page.getByText("Action items copied").waitFor();
  assert.match(await page.evaluate(() => navigator.clipboard.readText()), /printer\. \(You · Due Thursday\)/);
  await page.getByText("Copy notes").click();
  await page.getByText("Notes copied").waitFor();
  assert.equal(await page.evaluate(() => navigator.clipboard.readText()), "Look at the linen stock again.\nCheck the margin on page 16.");
  await page.click("#copy");
  await page.getByText("Summary copied").waitFor();
  assert.equal(await page.evaluate(() => navigator.clipboard.readText()), summary);
  await page.reload();
  await page.waitForSelector("#notes");
  await page.click("#results a");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForSelector("#notes");
  await page.locator("summary", { hasText: "Action items" }).click();
  await page.getByText("Notes", { exact: true }).click();
  await render(page, "details-phone");
  await page.click(".back");
  await page.locator("#results a").nth(1).click();
  await page.waitForSelector("#words");
  assert.equal(await page.locator("#meeting-details details").count(), 0);
});

test("details without a summary or transcript are visible and treated as text", async t => {
  const page = await fixture(t, "", {
    summary: null, notes: "<img src='/invalid'>", actionItems: [{ text: "<b>Proof</b>", owner: "<svg>" }],
  });
  await page.waitForSelector("#meeting-details p");
  assert.equal(await page.locator("#meeting-details details[open]").count(), 2);
  assert.equal(await page.locator("#meeting-details img, #meeting-details b, #meeting-details svg").count(), 0);
  assert.equal(await page.textContent("#meeting-details p"), "<img src='/invalid'>");
});

test("Action items groups by meeting, opens the selected task and preserves search and filter context", async t => {
  const tasks = [
    [{ text: "Send the revised proof to the printer.", owner: "You", due: "Thursday" },
      { text: "Bring both paper samples to the studio.", owner: "Studio", due: "Friday" }],
    [{ text: "Book the gallery for a walkthrough.", owner: "You", due: "Next week" }],
    [{ text: "Check the new cover stock.", owner: "Press team" }, { text: "Review the foldout dimensions." }],
  ];
  const page = await fixture(t, transcript, i => ({ actionItems: tasks[i] ?? [] }));
  const payloads = [];
  page.on("request", request => {
    if (request.url().endsWith("/owner/actions")) payloads.push(request.postDataJSON());
  });
  await page.fill("#query", "timeline");
  await page.waitForSelector("#results strong mark");
  assert.equal(payloads.length, 0);
  await page.focus("#actions-view");
  await page.keyboard.press("Enter");
  await page.waitForSelector(".selected-action");
  assert.equal(await page.locator("#results h3").count(), 3);
  assert.equal(await page.locator(".action-link").count(), 5);
  let reads = 0;
  page.on("request", request => {
    if (request.url().endsWith("/owner/read")) reads++;
  });
  assert.deepEqual(payloads, [{ offset: 0 }]);
  assert.equal(await page.textContent("#results small"), "You · Due Thursday");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("Enter");
  await page.waitForSelector('li.selected-action[data-action="1"]');
  assert.equal(await page.evaluate(() => document.activeElement.id), "reader");
  assert.match(await page.textContent(".selected-action"), /Bring both paper samples/);
  assert.equal(reads, 0);
  await render(page, "actions");
  await page.keyboard.press("Escape");
  await page.waitForSelector(".action-link:focus");
  await page.keyboard.press("ArrowDown");
  await page.keyboard.press("Enter");
  await page.locator("h1", { hasText: titles[1] }).waitFor();
  assert.match(await page.textContent(".selected-action"), /Book the gallery/);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.click(".back");
  await page.waitForSelector(".action-link:focus");
  await render(page, "actions-phone");
  await page.click("#filters");
  await page.selectOption("[name=source]", "ios");
  await page.click("#filter-dialog .primary");
  await page.waitForSelector(".action-link");
  assert.equal(await page.locator(".action-link").count(), 1);
  assert.deepEqual(payloads.at(-1), { offset: 0, source: "ios" });
  await page.click(".action-link");
  await page.waitForSelector(".selected-action");
  await render(page, "action-reader-phone");
  await page.click(".back");
  await page.click("#active-filters button");
  await page.keyboard.press("/");
  await page.waitForSelector("#query:focus");
  assert.equal(await page.inputValue("#query"), "timeline");
  await page.waitForSelector("#results strong mark");
});

test("action pagination resumes within one meeting and treats untrusted tasks as text", async t => {
  const page = await fixture(t, transcript, {
    actionItems: Array.from({ length: 27 }, (_, i) => ({ text: `Review <b>proof</b> ${i + 1}` })),
  }, { viewport: { width: 320, height: 568 }, isMobile: true, hasTouch: true });
  await page.tap("#actions-view");
  await page.waitForSelector(".action-link");
  assert.equal(await page.locator(".action-link").count(), 25);
  await page.tap("#more");
  await page.waitForSelector(".action-link:focus");
  assert.equal(await page.locator(".action-link").count(), 27);
  assert.equal(await page.locator("#results h3").count(), 1);
  assert.equal(await page.locator("#results b").count(), 0);
  await page.keyboard.press("Enter");
  await page.waitForSelector(".selected-action");
  assert.equal(await page.textContent(".selected-action"), "Review <b>proof</b> 26");
  assert.ok((await page.locator(".selected-action").boundingBox()).y < 520);
  await page.tap(".back");
  await page.waitForSelector(".action-link:focus");
  assert.equal(await page.textContent(".action-link:focus"), "Review <b>proof</b> 26");
  await page.keyboard.press("Enter");
  await page.waitForSelector(".selected-action");
  await page.reload();
  await page.waitForSelector(".selected-action");
  assert.equal(await page.getAttribute("#actions-view", "aria-pressed"), "true");
  assert.equal(await page.textContent(".selected-action"), "Review <b>proof</b> 26");
});

test("Action items retries failed lists and never infers tasks from a summary", async t => {
  const page = await fixture(t);
  await page.route("**/owner/actions", route => route.abort(), { times: 1 });
  await page.click("#actions-view");
  await page.getByText("Can’t load action items.").waitFor();
  await page.click("#retry-list");
  await page.getByRole("heading", { name: "No synced action items yet" }).waitFor();
  assert.equal(await page.isVisible("article"), false);
  assert.equal(await page.locator("#results a").count(), 0);
  await render(page, "actions-empty");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.getByText("No synced action items yet.", { exact: false }).waitFor();
  await page.setViewportSize({ width: 1280, height: 720 });
  await page.click("#no-actions button");
  await page.waitForSelector("#query:focus");
  await page.waitForSelector("#notes");
});

test("filter by device and local days, validate reversed dates, cancel and clear without losing search", async t => {
  const page = await fixture(t);
  await page.click("#filters");
  await page.selectOption("select[name=source]", "ios");
  await page.fill("[name=start]", "2026-10-14");
  await page.fill("[name=end]", "2026-10-13");
  await page.click("#filter-dialog .primary");
  assert.equal(await page.locator("[name=end]").evaluate(input => input.validity.customError), true);
  await page.fill("[name=end]", "2026-10-14");
  await page.click("#filter-dialog .primary");
  await page.waitForSelector("#words");
  assert.equal(await page.locator("#results a").count(), 3);
  assert.equal(await page.textContent("h1"), titles[1]);
  await render(page, "filtered");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.click("#filters");
  await render(page, "filter-phone");
  await page.click("#filter-dialog [type=reset]");
  await page.keyboard.press("Escape");
  await page.fill("#query", "timeline");
  await page.waitForSelector("#status:text('clearing filters')");
  await page.click("#active-filters button");
  await page.waitForSelector("#results a");
  assert.equal(await page.inputValue("#query"), "timeline");
  assert.equal(await page.textContent("#results strong"), titles[4]);
  assert.equal(await page.isVisible("#active-filters"), false);
});

test("owner options: private link, cancel by default, then delete exactly one synced copy", async t => {
  const page = await fixture(t);
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"]);
  const requests = [];
  page.on("request", request => {
    if (request.url().endsWith("/owner/delete")) requests.push(request.postDataJSON());
  });
  const id = (await page.locator("#results a").first().getAttribute("href")).slice(1);
  await page.click("#meeting-options");
  await page.click("#copy-link");
  await page.getByText("Private link copied").waitFor();
  assert.equal(await page.evaluate(() => navigator.clipboard.readText()), `${page.url()}#${id}`);
  await page.click("#meeting-options");
  await page.click("#remove");
  assert.equal(await page.textContent("#action-meeting"), titles[0]);
  assert.match(await page.textContent("#warning"), /next full upload restores it/);
  await page.waitForSelector("#cancel-action:focus");
  await page.keyboard.press("Enter");
  assert.equal(await page.isVisible("#meeting-dialog"), false);
  assert.equal(requests.length, 0);
  await page.reload();
  await page.click("#meeting-options");
  await render(page, "options");
  await page.click("#remove");
  await render(page, "delete");
  await page.keyboard.press("Escape");
  assert.equal(requests.length, 0);
  await page.setViewportSize({ width: 390, height: 844 });
  await page.click("#results a");
  await page.click("#meeting-options");
  await page.click("#remove");
  await render(page, "delete-phone");
  await page.locator("#confirm-delete").evaluate(button => { button.click(); button.click(); });
  await page.getByText("Synced copy deleted").waitFor();
  await page.waitForSelector("#results a");
  assert.deepEqual(requests, [{ id, title: titles[0], confirm: true }]);
  assert.equal(await page.textContent("#results strong"), titles[1]);
  assert.equal(await page.textContent("#words"), "");
  assert.equal(await page.textContent("#notes"), "");
  await page.reload();
  await page.waitForSelector("#results a");
  assert.equal(await page.textContent("#results strong"), titles[1]);
});

test("stale or failed deletion never hides a meeting or retries automatically", async t => {
  const page = await fixture(t);
  let requests = 0;
  await page.route("**/owner/delete", route => ++requests === 1
    ? route.fulfill({ status: 409 }) : route.abort());
  for (const message of ["changed", "Couldn’t confirm"]) {
    await page.click("#meeting-options");
    await page.click("#remove");
    await page.click("#confirm-delete");
    await page.getByText(message).waitFor();
    assert.equal(await page.isVisible("#confirm-delete"), false);
    assert.equal(await page.textContent("h1"), titles[0]);
    await page.click("#cancel-action");
    await page.waitForSelector("#notes");
  }
  assert.equal(requests, 2);
});

test("large transcripts: late search, private turn links, pagination and unabridged copy", async t => {
  const lines = Array.from({ length: 6200 }, (_, i) =>
    `[${new Date(i * 1000).toISOString().slice(11, 19)}] Studio: The natural paper stock was approved for the next run after the color check.`);
  lines.splice(6140, 7,
    "[1:42:20] Me: Are we still on track for Thursday?",
    "[1:42:21] Studio: The cover is ready. We just need a final count.",
    "[1:42:22] Me: Four hundred copies, including the samples.",
    "[1:42:23] Me: Please confirm the bindery reservation by Friday.",
    "[1:42:24] Studio: I’ll call them this afternoon.",
    "[1:42:25] Me: Thanks. What about the foldout?",
    "[1:42:26] Studio: It’s in the center of the new proof.");
  const text = lines.join("\n");
  const page = await fixture(t, text);
  await page.context().grantPermissions(["clipboard-read", "clipboard-write"]);
  await page.fill("#query", "bindery");
  await page.waitForSelector("#words mark");
  assert.equal(await page.textContent("#words mark"), "bindery");
  assert.ok((await page.locator("#words mark").boundingBox()).y < 650);
  assert.equal(await page.locator(".turn").count(), 200);
  await page.click(".stamp[aria-label$='1:42:23']");
  await page.getByText("Private link copied").waitFor();
  const link = await page.evaluate(() => navigator.clipboard.readText());
  assert.match(link, /^http:\/\/127\.0\.0\.1:\d+\/#[a-f0-9-]{36}\/turn\/6143\/1:42:23$/);
  await page.goto(link);
  await page.reload();
  await page.waitForSelector(".turn.target");
  assert.equal((await page.locator(".toolbar").boundingBox()).y, 0);
  assert.equal(await page.textContent(".target p"), "Please confirm the bindery reservation by Friday.");
  assert.ok((await page.locator(".target").boundingBox()).y < 650);
  await render(page, "linked");
  await page.setViewportSize({ width: 390, height: 844 });
  await page.waitForSelector(".turn.target");
  await render(page, "linked-phone");
  await page.click("#copy");
  await page.getByText("Transcript copied").waitFor();
  assert.ok(await page.evaluate(async expected => await navigator.clipboard.readText() === expected, text));
  await page.getByText("Previous", { exact: true }).click();
  assert.equal(await page.textContent(".parts span"), "30 / 31");
  await page.getByText("Next", { exact: true }).click();
  assert.equal(await page.textContent(".parts span"), "31 / 31");
  await page.getByText("Full text").click();
  assert.equal(await page.textContent(".passages"), text);
  await page.getByText("Show parts").click();
  await page.waitForSelector(".target");
  await page.goto(link.replace("1:42:23", "1:42:24"));
  await page.getByText("Linked passage not found").waitFor();
  assert.equal(await page.locator(".target").count(), 0);
});
