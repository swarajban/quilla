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

async function fixture(t) {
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
      summary: i === 1 ? null : summary, transcript,
    });
  }
  const browser = await chromium.launch({ executablePath: process.env.CHROME ?? "/usr/bin/google-chrome" });
  t.after(() => browser.close());
  const page = await browser.newPage({ timezoneId: "UTC", reducedMotion: "reduce" });
  page.setDefaultTimeout(4000);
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
