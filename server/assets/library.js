const $ = selector => document.querySelector(selector);
const results = $("#results");
const reader = $("#reader");
const input = $("#query");
const wide = matchMedia("(min-width: 800px)");
const date = new Intl.DateTimeFormat("en", { dateStyle: "full" });
const time = new Intl.DateTimeFormat("en", { timeStyle: "short" });
let current, nextOffset, lastDay, searchTimer, copyTimer, listing, reading;

async function load(path, data, signal) {
  const response = await fetch(`/owner/${path}`, {
    method: "POST", signal,
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data),
  });
  if (response.status === 401) location.reload();
  if (!response.ok) throw new Error("Library unavailable");
  return response.json();
}

function element(tag, text) {
  const node = document.createElement(tag);
  node.textContent = text;
  return node;
}

function duration(ms) {
  if (ms < 60_000) return `${Math.floor(ms / 1000)} sec`;
  const minutes = Math.floor(ms / 60_000);
  return minutes < 60 ? `${minutes} min` : `${Math.floor(minutes / 60)} hr ${minutes % 60} min`;
}

function searchPattern() {
  const terms = input.value.match(/[\p{L}\p{N}]+/gu);
  return terms && new RegExp(`(${terms.join("|")})`, "giu");
}

function highlight(node) {
  const pattern = searchPattern();
  if (!pattern) return;
  const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
  const nodes = [];
  while (walker.nextNode()) nodes.push(walker.currentNode);
  let remaining = 500;
  for (const text of nodes) {
    if (!remaining) break;
    let end = 0;
    const fragment = document.createDocumentFragment();
    for (const match of text.data.matchAll(pattern)) {
      fragment.append(text.data.slice(end, match.index), element("mark", match[0]));
      end = match.index + match[0].length;
      if (!--remaining) break;
    }
    if (!end) continue;
    fragment.append(text.data.slice(end));
    text.replaceWith(fragment);
  }
}

function addRow(item) {
  const started = new Date(item.startedAt);
  const day = date.format(started);
  if (day !== lastDay) {
    const yesterday = new Date();
    yesterday.setDate(yesterday.getDate() - 1);
    const label = day === date.format(new Date()) ? "Today"
      : day === date.format(yesterday) ? "Yesterday"
      : started.toLocaleDateString("en", { weekday: "short", month: "short", day: "numeric",
        year: started.getFullYear() === new Date().getFullYear() ? undefined : "numeric" });
    results.append(element("h2", label));
    lastDay = day;
  }
  const link = document.createElement("a");
  link.href = `#${item.id}`;
  link.append(element("strong", item.title));
  if (item.excerpt && item.title !== item.excerpt) link.append(element("p", item.excerpt));
  highlight(link);
  link.append(" ", element("small", `${time.format(started)}  ·  ${duration(item.durationMs)}`));
  results.append(link);
}

async function list(offset = 0) {
  listing?.abort();
  const controller = listing = new AbortController();
  $("#more").hidden = true;
  $("#status").textContent = "Loading meetings…";
  try {
    const page = await load("list", { query: input.value, offset }, controller.signal);
    if (!offset) {
      results.replaceChildren();
      lastDay = null;
      $("nav").scrollTop = 0;
    }
    page.meetings.forEach(addRow);
    nextOffset = page.nextOffset;
    $("#more").hidden = nextOffset === null;
    $("#status").textContent = "";
    if (!results.childElementCount) {
      $("#status").textContent = input.value.trim() ? "No matches. Try another word."
        : "No meetings yet. Upload a meeting from your Mac or iPhone to see it here.";
    }
    if (!offset) select();
  } catch (error) {
    if (error.name !== "AbortError") $("#status").textContent = "Can’t load meetings. Refresh to try again.";
  }
}

function showTranscript() {
  const words = $("#words");
  if (words.hasChildNodes()) return;
  if (current.transcript.length > 500_000) {
    words.textContent = current.transcript;
    highlight(words);
    return;
  }
  const lines = current.transcript.split("\n");
  for (const line of lines) {
    const label = line.match(/^(\[\d+:\d\d(?::\d\d)?\])\s*([^:\n]{1,40}:)?\s*/);
    if (label) {
      const heading = element("strong", label[2] ?? "");
      heading.prepend(element("span", label[1]));
      words.append(heading, line.slice(label[0].length));
    } else {
      words.append(line);
    }
    words.append("\n");
  }
  if (!current.transcript.trim()) words.textContent = "No transcript was uploaded.";
  highlight(words);
}

function switchView(transcript) {
  if (transcript) showTranscript();
  $("#summary").setAttribute("aria-pressed", !transcript);
  $("#transcript").setAttribute("aria-pressed", transcript);
  $("#notes").hidden = transcript;
  $("#words").hidden = !transcript;
  $("#copy").hidden = !(transcript ? current.transcript : current.summary)?.trim();
  $("#copy span").textContent = "Copy";
  reader.scrollTop = 0;
  const first = $(transcript ? "#words mark" : "#notes mark");
  if (first && first.getBoundingClientRect().top > reader.clientHeight - 60) {
    first.scrollIntoView({ block: "center" });
  }
}

async function select() {
  reading?.abort();
  const controller = reading = new AbortController();
  const selected = location.hash.slice(1);
  document.body.classList.toggle("reading", !!selected);
  const id = selected || (wide.matches && results.querySelector("a")?.hash.slice(1));
  results.querySelectorAll("a").forEach(link => link.setAttribute("aria-current", link.hash === `#${id}`));
  $("article").hidden = true;
  $("#notice").textContent = id ? "Opening meeting…" : "";
  if (!id) return;
  try {
    current = await load("read", { id }, controller.signal);
    const started = new Date(current.startedAt);
    $("#date").textContent = date.format(started);
    $("h1").textContent = current.title;
    $("#time").textContent = time.format(started);
    $("#duration").textContent = duration(current.durationMs);
    $("#device-icon").setAttribute("href", `#${current.source}`);
    $("#device").textContent = current.source === "mac" ? "Mac" : "iPhone";
    $("#notes").innerHTML = current.html;
    highlight($("#notes"));
    $("#words").replaceChildren();
    const hasSummary = !!current.summary?.trim();
    $("#summary").disabled = !hasSummary;
    $("#summary").title = hasSummary ? "" : "No summary uploaded";
    $("#notice").textContent = "";
    $("article").hidden = false;
    const pattern = searchPattern();
    const transcriptOnly = pattern && !$("#notes mark") && !pattern.test(current.title) && pattern.test(current.transcript);
    switchView(!hasSummary || !!transcriptOnly);
    if (selected && !wide.matches) reader.focus();
  } catch (error) {
    if (error.name !== "AbortError") $("#notice").textContent = "Can’t open this meeting. Try another or refresh.";
  }
}

input.addEventListener("input", () => {
  listing?.abort();
  history.replaceState(null, "", "/");
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => list(), 180);
});
$("#more").onclick = () => list(nextOffset);
$("#summary").onclick = () => switchView(false);
$("#transcript").onclick = () => switchView(true);
$("#copy").onclick = async () => {
  try {
    await navigator.clipboard.writeText($("#words").hidden ? current.summary : current.transcript);
    $("#copy span").textContent = "Copied";
  } catch {
    $("#copy span").textContent = "Copy failed";
  }
  clearTimeout(copyTimer);
  copyTimer = setTimeout(() => $("#copy span").textContent = "Copy", 2000);
};
window.addEventListener("keydown", event => {
  if (event.key !== "/" || event.target === input || event.metaKey || event.ctrlKey) return;
  event.preventDefault();
  if (!wide.matches) {
    location.hash = "";
    document.body.classList.remove("reading");
  }
  input.focus();
});
window.addEventListener("hashchange", select);
window.addEventListener("pageshow", event => { if (event.persisted) location.reload(); });
wide.addEventListener("change", select);
list();
