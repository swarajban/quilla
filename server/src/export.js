import { DatabaseSync } from "node:sqlite";
import { pipeline } from "node:stream/promises";
import { setImmediate } from "node:timers/promises";
import { z } from "zod";

const request = z.strictObject({});

export async function* exportRows(path, db) {
  const snapshot = path === ":memory:" ? db : new DatabaseSync(path, { readOnly: true, timeout: 3000 });
  try {
    const rows = snapshot.prepare(`
      SELECT m.id, m.title, m.startedAt, m.durationMs, m.source, m.transcript, m.summary, d.notes, d.actionItems
      FROM meetings m LEFT JOIN details d USING(id)
      ORDER BY m.startedAt DESC, m.id
    `);
    for (const row of rows.iterate()) {
      row.actionItems = JSON.parse(row.actionItems ?? "[]");
      yield JSON.stringify(row) + "\n";
      await setImmediate();
    }
  } finally {
    if (snapshot !== db) snapshot.close();
  }
}

export function downloadLibrary(library) {
  let exporting = false;
  return async (req, res) => {
    if (!request.safeParse(req.body).success) return res.sendStatus(400);
    if (exporting) return res.set("Retry-After", "30").sendStatus(429);
    exporting = true;
    try {
      res.attachment("quilla-library.ndjson").type("application/x-ndjson");
      await pipeline(library.exportRows(), res, { signal: AbortSignal.timeout(120_000) });
    } finally {
      exporting = false;
    }
  };
}
