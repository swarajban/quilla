import assert from "node:assert/strict";
import test from "node:test";
import { findMatches } from "../assets/find.js";

test("local transcript find matches literal phrases at original UTF-16 offsets", () => {
  const text = "📌 İ. First [draft]? first [Draft]?";
  const found = findMatches(text, "first [draft]?");
  assert.deepEqual(found.offsets.map(start => text.slice(start, start + 14)), ["First [draft]?", "first [Draft]?"]);
  assert.deepEqual(findMatches(text, ".*").offsets, []);
  assert.deepEqual(findMatches(text, "").offsets, []);
  assert.deepEqual(findMatches("one/two", "/").offsets, [3]);
});

test("dense matches are bounded and indicate truncation", () => {
  const result = findMatches("a".repeat(10001), "a");
  assert.equal(result.offsets.length, 10000);
  assert.equal(result.limited, true);
  assert.equal(findMatches("a".repeat(10000), "a").limited, false);
});
