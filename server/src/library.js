import { DatabaseSync } from "node:sqlite";
import { z } from "zod";

export const meetingId = z.string().regex(/^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/);
const text = z.string().refine(value => !value.includes("\0") && value.isWellFormed());
export const meeting = z.strictObject({
  title: text.trim().min(1).max(500),
  startedAt: z.string().transform(value => value.replace(/\+00:00$/, "Z"))
    .pipe(z.iso.datetime()).transform(value => new Date(value).toISOString()),
  durationMs: z.int().nonnegative(),
  source: z.enum(["mac", "ios"]),
  transcript: text,
  summary: text.max(200_000).nullable(),
});
export const pagination = {
  limit: z.int().min(1).max(50).default(25),
  offset: z.int().nonnegative().default(0),
};
export const query = text.trim().max(200);

export function openLibrary(path) {
  const db = new DatabaseSync(path);
  db.exec(`
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = FULL;
    CREATE TABLE IF NOT EXISTS meetings (
      id TEXT PRIMARY KEY, title TEXT NOT NULL, startedAt TEXT NOT NULL,
      durationMs INTEGER NOT NULL, source TEXT NOT NULL, transcript TEXT NOT NULL, summary TEXT
    ) STRICT;
    CREATE INDEX IF NOT EXISTS by_date ON meetings(startedAt DESC, id);
    CREATE VIRTUAL TABLE IF NOT EXISTS search USING fts5(
      title, summary, transcript, content='meetings', content_rowid='rowid',
      tokenize='unicode61 remove_diacritics 2'
    );
    CREATE TRIGGER IF NOT EXISTS on_insert AFTER INSERT ON meetings BEGIN
      INSERT INTO search(rowid,title,summary,transcript)
      VALUES (new.rowid,new.title,new.summary,new.transcript);
    END;
    CREATE TRIGGER IF NOT EXISTS on_update AFTER UPDATE ON meetings BEGIN
      INSERT INTO search(search,rowid,title,summary,transcript)
      VALUES ('delete',old.rowid,old.title,old.summary,old.transcript);
      INSERT INTO search(rowid,title,summary,transcript)
      VALUES (new.rowid,new.title,new.summary,new.transcript);
    END;
  `);

  const upsert = db.prepare(`
    INSERT INTO meetings VALUES ($id,$title,$startedAt,$durationMs,$source,$transcript,$summary)
    ON CONFLICT(id) DO UPDATE SET
      title=excluded.title, startedAt=excluded.startedAt, durationMs=excluded.durationMs,
      source=excluded.source, transcript=excluded.transcript, summary=excluded.summary
  `);
  const read = db.prepare("SELECT * FROM meetings WHERE id=?");
  const fields = "m.id, m.title, m.startedAt, m.durationMs, m.source";
  const order = "ORDER BY m.startedAt DESC, m.id LIMIT ? OFFSET ?";
  const recent = db.prepare(`SELECT ${fields} FROM meetings m ${order}`);
  const matches = db.prepare(`
    SELECT ${fields}, substr(snippet(search,-1,'','','…',20),1,500) AS excerpt
    FROM search JOIN meetings m ON m.rowid=search.rowid WHERE search MATCH ? ${order}
  `);

  return {
    save: (id, data) => upsert.run({ id, ...data }),
    get: id => read.get(id),
    list({ query = "", limit, offset }) {
      const terms = query.match(/[\p{L}\p{N}]+/gu) ?? [];
      const expression = terms.map(term => `"${term}"*`).join(" AND ");
      const rows = !query ? recent.all(limit + 1, offset)
        : expression ? matches.all(expression, limit + 1, offset) : [];
      return {
        meetings: rows.slice(0, limit),
        nextOffset: rows.length > limit ? offset + limit : null,
      };
    },
    close: () => db.close(),
  };
}
