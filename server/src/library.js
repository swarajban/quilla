import { DatabaseSync } from "node:sqlite";
import { z } from "zod";
import { actionListing, listing } from "./listing.js";
import { searchQueue } from "./search.js";
import { exportRows } from "./export.js";
import { sessions } from "./sessions.js";

export const meetingId = z.string().regex(/^[\da-f]{8}-(?:[\da-f]{4}-){3}[\da-f]{12}$/);
const text = z.string().refine(value => !value.includes("\0") && value.isWellFormed());
const timestamp = z.string().transform(value => value.replace(/\+00:00$/, "Z"))
  .pipe(z.iso.datetime()).transform(value => new Date(value).toISOString());
const source = z.enum(["mac", "ios"]);
const label = text.trim().min(1).max(200);
export const actionItem = z.strictObject({
  text: text.trim().min(1).max(2000),
  owner: label.optional(),
  due: label.optional(),
});
export const meeting = z.strictObject({
  title: text.trim().min(1).max(500),
  startedAt: timestamp,
  durationMs: z.int().nonnegative(),
  source,
  transcript: text,
  summary: text.max(200_000).nullable(),
  notes: text.max(1_000_000).nullable().optional(),
  actionItems: z.array(actionItem).max(100).optional(),
});
export const filters = {
  source: source.optional(),
  from: timestamp.optional(),
  before: timestamp.optional(),
};
export const pagination = {
  limit: z.int().min(1).max(50).default(25),
  offset: z.int().nonnegative().default(0),
};
export const query = text.trim().max(200);

export function openLibrary(path) {
  const db = new DatabaseSync(path);
  try {
    return initialize(db, path);
  } catch (error) {
    db.close();
    throw error;
  }
}

function initialize(db, path) {
  db.exec(`
    PRAGMA busy_timeout = 3000;
    PRAGMA foreign_keys = ON;
    PRAGMA journal_mode = WAL;
    PRAGMA synchronous = FULL;
    BEGIN IMMEDIATE;
    CREATE TABLE IF NOT EXISTS meetings (
      id TEXT PRIMARY KEY, title TEXT NOT NULL, startedAt TEXT NOT NULL,
      durationMs INTEGER NOT NULL, source TEXT NOT NULL, transcript TEXT NOT NULL, summary TEXT
    ) STRICT;
    CREATE INDEX IF NOT EXISTS by_date ON meetings(startedAt DESC, id);
    CREATE TABLE IF NOT EXISTS details (
      id TEXT PRIMARY KEY REFERENCES meetings(id) ON DELETE CASCADE,
      notes TEXT, actionItems TEXT NOT NULL
    ) STRICT;
    DROP TRIGGER IF EXISTS clear_details;
    CREATE TRIGGER IF NOT EXISTS clear_replaced_details AFTER UPDATE OF transcript ON meetings BEGIN
      DELETE FROM details WHERE id=old.id;
    END;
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
    CREATE TRIGGER IF NOT EXISTS on_delete AFTER DELETE ON meetings BEGIN
      INSERT INTO search(search,rowid,title,summary,transcript)
      VALUES ('delete',old.rowid,old.title,old.summary,old.transcript);
    END;
    COMMIT;
  `);

  const upsert = db.prepare(`
    INSERT INTO meetings VALUES ($id,$title,$startedAt,$durationMs,$source,$transcript,$summary)
    ON CONFLICT(id) DO UPDATE SET
      title=excluded.title, startedAt=excluded.startedAt, durationMs=excluded.durationMs,
      source=excluded.source, transcript=excluded.transcript, summary=excluded.summary
  `);
  const read = db.prepare("SELECT * FROM meetings WHERE id=?");
  const rename = db.prepare("UPDATE meetings SET title=$title WHERE id=$id AND title<>$title");
  const remove = db.prepare("DELETE FROM meetings WHERE id=? AND title=?");
  const saveDetails = db.prepare("INSERT INTO details (id,notes,actionItems) VALUES (?,?,?)");
  const full = db.prepare("SELECT m.*, d.notes, d.actionItems FROM meetings m LEFT JOIN details d USING(id) WHERE m.id=?");
  const passages = new Map(["transcript", "summary", "notes"].map(field => [
    field, db.prepare(`
      SELECT m.id, m.title, m.startedAt, m.durationMs, m.source, substr(${field}, ?, ?) AS text
      FROM meetings m LEFT JOIN details d USING(id) WHERE m.id=?
    `),
  ]));
  const list = listing(db);
  const queue = path === ":memory:" ? null : searchQueue(path);

  return {
    save(id, { notes = null, actionItems = [], ...data }) {
      db.exec("BEGIN IMMEDIATE");
      try {
        upsert.run({ id, ...data });
        if (notes !== null || actionItems.length) saveDetails.run(id, notes, JSON.stringify(actionItems));
        db.exec("COMMIT");
      } catch (error) {
        if (db.isTransaction) db.exec("ROLLBACK");
        throw error;
      }
    },
    get: id => read.get(id),
    rename: (id, title) => rename.run({ id, title }),
    remove: (id, title) => remove.run(id, title).changes === 1,
    read(id) {
      const row = full.get(id);
      if (row) row.actionItems = JSON.parse(row.actionItems ?? "[]");
      return row;
    },
    list,
    sessions: ownerTag => sessions(db, ownerTag),
    exportRows: () => exportRows(path, db),
    actions: actionListing(db),
    passage(field, { id, offset, limit }) {
      const row = passages.get(field).get(offset + 1, limit + 1, id);
      if (!row) return;
      const characters = Array.from(row.text ?? "");
      const more = characters.length > limit;
      if (more) row.text = characters.slice(0, limit).join("");
      return { ...row, offset, nextOffset: more ? offset + limit : null };
    },
    search: (args, signal) => queue && args.query ? queue.run(args, signal) : list(args),
    close() {
      db.close();
      return queue?.close();
    },
  };
}
