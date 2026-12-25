import assert from "node:assert/strict";
import test from "node:test";
import { transcriptPages, turn } from "../assets/transcript.js";
import { prefixes, transcriptMatch } from "../assets/search.js";

test("turns preserve iPhone prose, Mac speaker labels and unmapped lines", () => {
  assert.deepEqual(turn("[00:00:05] One thought: leave it as is.", "ios"),
    { time: "00:00:05", speaker: "", text: "One thought: leave it as is." });
  assert.deepEqual(turn("[1:23:45] Speaker 2: Check at 4:30.", "mac"),
    { time: "1:23:45", speaker: "Speaker 2", text: "Check at 4:30." });
  assert.deepEqual(turn("[0:02] Plain text", "mac"), { time: "0:02", speaker: "", text: "Plain text" });
  assert.equal(turn("a plain line", "mac"), undefined);
});

test("page boundaries use original Unicode offsets and never create a trailing empty page", () => {
  const block = "🌾 Café\r\n".repeat(200);
  assert.deepEqual(transcriptPages(""), [0]);
  assert.deepEqual(transcriptPages(block), [0]);
  assert.deepEqual(transcriptPages(block + "last"), [0, block.length]);
  assert.deepEqual(transcriptPages(block + block), [0, block.length]);
});

test("search targets the first term not already found in the title or summary", () => {
  const item = { title: "Stock", summary: "Print", transcript: "Stock\nPrint\nCafé" };
  assert.equal(transcriptMatch(item, prefixes("print stock cafe")).index, 12);
  assert.equal(transcriptMatch(item, prefixes("print stock")), undefined);
});
