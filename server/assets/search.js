export function searchTerms(query) {
  return query.normalize("NFC").match(/[\p{L}\p{N}]+/gu) ?? [];
}

function fold(word) {
  const lower = word.toLowerCase();
  if (/^\p{ASCII}+$/u.test(lower)) return lower;
  return lower.normalize("NFD").replace(/(\p{Script=Latin})\p{M}+/gu, "$1").normalize("NFC");
}

export function prefixes(query) {
  return searchTerms(query).map(fold);
}

export function* matchingWords(text, terms) {
  if (!terms.length) return;
  for (const match of text.matchAll(/[\p{L}\p{N}][\p{L}\p{N}\p{M}]*/gu)) {
    const key = fold(match[0]);
    if (terms.some(term => key.startsWith(term))) yield { index: match.index, word: match[0], key };
  }
}

export function resultPreview(excerpt, terms) {
  const text = excerpt
    .replace(/^ {0,3}#{1,6}[ \t]+/gm, "")
    .replace(/\*\*([^\n*]+)\*\*/g, "$1")
    .replace(/`([^`\n]+)`/g, "$1")
    .replace(/[ \t]+/g, " ").trim();
  const hit = matchingWords(text, terms).next().value;
  if (!hit) return text;
  const line = text.lastIndexOf("\n", hit.index) + 1;
  if (hit.index - line <= 24) return text.slice(line);
  const prefix = text.slice(hit.index - 24, hit.index);
  const sentence = prefix.match(/[.!?] ([^.!?]*)$/);
  if (sentence) return sentence[1] + text.slice(hit.index);
  const boundary = prefix.indexOf(" ");
  return `… ${boundary === -1 ? "" : prefix.slice(boundary + 1)}${text.slice(hit.index)}`;
}

export function transcriptMatch({ title, summary, transcript }, terms) {
  if (!terms.length) return;
  let missing = terms;
  for (const { key } of matchingWords(`${title}\n${summary ?? ""}`, terms)) {
    missing = missing.filter(term => !key.startsWith(term));
    if (!missing.length) return;
  }
  return matchingWords(transcript, missing).next().value;
}

export function opensTranscript(item, terms, match = transcriptMatch(item, terms)) {
  return !item.summary?.trim() || !!match;
}
