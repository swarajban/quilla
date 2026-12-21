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

export function opensTranscript({ title, summary, transcript }, terms) {
  if (!summary?.trim()) return true;
  if (!terms.length) return false;
  let missing = terms;
  for (const { key } of matchingWords(`${title}\n${summary}`, terms)) {
    missing = missing.filter(term => !key.startsWith(term));
    if (!missing.length) return false;
  }
  return !matchingWords(transcript, missing).next().done;
}
