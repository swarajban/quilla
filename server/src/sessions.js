export function sessions(db, ownerTag) {
  if (!ownerTag) {
    if (db.prepare("SELECT 1 FROM sqlite_schema WHERE type='table' AND name='owner_sessions'").get()) {
      db.exec("DELETE FROM owner_sessions");
    }
    const active = new Map();
    return {
      get: digest => active.get(digest),
      set(digest, expires) {
        if (active.size >= 32) active.delete(active.keys().next().value);
        active.set(digest, expires);
      },
      delete: digest => active.delete(digest),
    };
  }

  db.exec(`
    CREATE TABLE IF NOT EXISTS owner_sessions (
      digest TEXT PRIMARY KEY, expires INTEGER NOT NULL, ownerTag TEXT NOT NULL
    ) STRICT;
    CREATE TRIGGER IF NOT EXISTS limit_sessions AFTER INSERT ON owner_sessions BEGIN
      DELETE FROM owner_sessions WHERE rowid IN (
        SELECT rowid FROM owner_sessions ORDER BY expires DESC, rowid DESC LIMIT -1 OFFSET 32
      );
    END;
  `);
  db.prepare("DELETE FROM owner_sessions WHERE expires <= ? OR ownerTag <> ?").run(Date.now(), ownerTag);
  const read = db.prepare("SELECT expires FROM owner_sessions WHERE digest=? AND ownerTag=?");
  const insert = db.prepare("INSERT INTO owner_sessions (digest,expires,ownerTag) VALUES (?,?,?)");
  const remove = db.prepare("DELETE FROM owner_sessions WHERE digest=?");
  return {
    get: digest => digest && read.get(digest, ownerTag)?.expires,
    set: (digest, expires) => insert.run(digest, expires, ownerTag),
    delete: digest => digest && remove.run(digest),
  };
}
