import assert from "node:assert/strict";
import test from "node:test";
import { listFilters } from "../assets/filters.js";

test("date filters include the last local day across both daylight-saving transitions", t => {
  const original = process.env.TZ;
  t.after(() => {
    if (original === undefined) delete process.env.TZ;
    else process.env.TZ = original;
  });
  process.env.TZ = "America/Chicago";
  assert.deepEqual(listFilters({ source: "ios", start: "2026-03-08", end: "2026-03-08" }), {
    source: "ios", from: "2026-03-08T06:00:00.000Z", before: "2026-03-09T05:00:00.000Z",
  });
  assert.deepEqual(listFilters({ start: "2026-11-01", end: "2026-11-01" }), {
    from: "2026-11-01T05:00:00.000Z", before: "2026-11-02T06:00:00.000Z",
  });
  assert.deepEqual(listFilters({ source: "", start: "", end: "" }), {});
  assert.deepEqual(listFilters({ source: "mac", end: "9999-12-31" }), { source: "mac" });
});
