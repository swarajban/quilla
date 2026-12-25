import { matchingWords, prefixes, searchTerms } from "../assets/search.js";

function prefixExpression(term) {
  const decomposed = term.normalize("NFD");
  return term === decomposed ? `"${term}"*` : `("${term}"* OR "${decomposed}"*)`;
}

function excerpt(row, terms) {
  for (const text of [row.title, row.summary, row.transcript]) {
    if (!text) continue;
    const hit = matchingWords(text, terms).next().value;
    if (!hit) continue;
    if (text.length <= 500) return text;
    let start = Math.max(0, hit.index - 100);
    if (start && /[\uDC00-\uDFFF]/.test(text[start])) start++;
    const prefix = start ? "…" : "";
    let end = start + 500 - prefix.length;
    if (end < text.length && /[\uD800-\uDBFF]/.test(text[end - 1])) end--;
    return prefix + text.slice(start, end);
  }
  const fallback = row.transcript || row.summary || row.title;
  return fallback.slice(0, 500).replace(/[\uD800-\uDBFF]$/, "");
}

const fields = "m.id, m.title, m.startedAt, m.durationMs, m.source";
const where = "m.startedAt >= $from AND m.startedAt < $before AND ($source IS NULL OR m.source=$source)";
function parameters({ limit, offset, from = "", before = "9999-12-31T24:00:00Z", source = null }) {
  return { from, before, source, limit, offset };
}

export function actionListing(db) {
  const actions = db.prepare(`
    SELECT ${fields}, a.value AS item
    FROM meetings m JOIN details d ON d.id=m.id, json_each(d.actionItems) a
    WHERE ${where}
    ORDER BY m.startedAt DESC, m.id, a.key LIMIT $limit + 1 OFFSET $offset
  `);
  return args => {
    const rows = actions.all(parameters(args));
    const actionItems = rows.slice(0, args.limit).map(({ item, ...meeting }) => ({
      meeting, ...JSON.parse(item),
    }));
    return { actionItems, nextOffset: rows.length > args.limit ? args.offset + args.limit : null };
  };
}

export function listing(db) {
  const page = "ORDER BY m.startedAt DESC, m.id LIMIT $limit + 1 OFFSET $offset";
  const recent = db.prepare(`SELECT ${fields} FROM meetings m WHERE ${where} ${page}`);
  const matches = db.prepare(`
    SELECT ${fields} FROM search JOIN meetings m ON m.rowid=search.rowid
    WHERE search MATCH $expression AND ${where} ${page}
  `);
  const content = db.prepare("SELECT title, summary, transcript FROM meetings WHERE id=?");

  return args => {
    const { query = "", limit, offset } = args;
    const params = parameters(args);
    const expression = [...new Set(searchTerms(query))].map(prefixExpression).join(" AND ");
    if (query && !expression) return { meetings: [], nextOffset: null };
    db.exec("BEGIN");
    try {
      const rows = expression ? matches.all({ expression, ...params }) : recent.all(params);
      const meetings = rows.slice(0, limit);
      if (expression) {
        const terms = prefixes(query);
        for (const row of meetings) row.excerpt = excerpt(content.get(row.id), terms);
      }
      return { meetings, nextOffset: rows.length > limit ? offset + limit : null };
    } finally {
      db.exec("ROLLBACK");
    }
  };
}
