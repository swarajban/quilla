import assert from "node:assert/strict";
import test from "node:test";
import { prefixes, resultPreview } from "../assets/search.js";

test("result previews start near the match, preferring a sentence or line over a clipped word", () => {
  const query = prefixes("cafe");
  const hit = "Compare the Café proofs.";
  assert.equal(resultPreview("## New collection\n\nCompare the **Café** proofs.", query), hit);
  assert.equal(resultPreview(`Previous sentence is not relevant. ${hit}`, query), hit);
  assert.equal(resultPreview(`[0:04] First speaker\n[0:09] Me: Café`, query), "[0:09] Me: Café");
  assert.equal(resultPreview("🪶".repeat(200) + " Café", query), "… Café");
  assert.equal(resultPreview("## Café\n`draft`", query), "Café\ndraft");
  assert.equal(resultPreview("Café <img src='/x'>", query), "Café <img src='/x'>");
});
