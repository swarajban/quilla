import { matchingWords, opensTranscript, prefixes, resultPreview, transcriptMatch } from "./search.js";
import { renderTranscript } from "./transcript.js";
import { setupFilters } from "./filters.js";
import { setupMeetingActions } from "./meeting-actions.js";
import { attribution, renderDetails } from "./meeting-details.js";

const $ = selector => document.querySelector(selector);
const results = $("#results");
const reader = $("#reader");
const input = $("#query");
const wide = matchMedia("(min-width: 800px)");
const date = new Intl.DateTimeFormat("en", { dateStyle: "full" });
const time = new Intl.DateTimeFormat("en", { timeStyle: "short" });
let current, nextOffset, lastDay, searchTimer, noticeTimer, listing, reading;
let openFirst = false;
let filters = {};
let searchAvailableAt = 0;
let disposeTranscript;
let actionView = false;
let lastMeeting, actionIndex;

async function post(path, data, signal) {
  const response = await fetch(`/owner/${path}`, {
    method: "POST", signal,
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(data),
  });
  if (response.status === 401) location.reload();
  return response;
}

async function load(path, data, signal) {
  const response = await post(path, data, AbortSignal.any([signal, AbortSignal.timeout(30000)]));
  if (!response.ok) throw response;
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

function highlight(node, preferred) {
  if (actionView) return;
  const terms = prefixes(input.value);
  if (!terms.length) return;
  const walker = document.createTreeWalker(node, NodeFilter.SHOW_TEXT);
  const nodes = [];
  while (walker.nextNode()) nodes.push(walker.currentNode);
  let remaining = 500;
  for (const text of nodes) {
    if (!remaining && !preferred) break;
    let end = 0;
    const fragment = document.createDocumentFragment();
    for (const { index, word, key } of matchingWords(text.data, terms)) {
      if (!remaining && key !== preferred) continue;
      const mark = element("mark", word);
      if (key === preferred) {
        mark.className = "primary-hit";
        preferred = undefined;
      }
      fragment.append(text.data.slice(end, index), mark);
      end = index + word.length;
      if (remaining) remaining--;
      if (!remaining && !preferred) break;
    }
    if (!end) continue;
    fragment.append(text.data.slice(end));
    text.replaceWith(fragment);
  }
}

function addDay(started) {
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
}

function addAction(action) {
  const { meeting } = action;
  if (lastMeeting !== meeting.id) {
    const started = new Date(meeting.startedAt);
    addDay(started);
    const heading = element("h3", meeting.title);
    const clock = element("time", time.format(started));
    clock.dateTime = meeting.startedAt;
    heading.append(" · ", clock);
    results.append(heading);
    lastMeeting = meeting.id;
    actionIndex = 0;
  }
  const link = element("a", action.text);
  link.className = "action-link";
  link.href = `#${meeting.id}/action/${actionIndex++}`;
  const details = attribution(action);
  if (details) link.append(element("small", details));
  results.append(link);
}

function addRow(item) {
  const started = new Date(item.startedAt);
  addDay(started);
  const link = document.createElement("a");
  link.href = `#${item.id}`;
  link.append(element("strong", item.title));
  if (item.excerpt && item.title !== item.excerpt) {
    link.append(element("p", resultPreview(item.excerpt, prefixes(input.value))));
  }
  highlight(link);
  link.append(" ", element("small", `${time.format(started)}  ·  ${duration(item.durationMs)}`));
  results.append(link);
}

async function list(offset = 0) {
  listing?.abort();
  const controller = listing = new AbortController();
  $("#more").hidden = true;
  $("#retry-list").hidden = true;
  $("#status").textContent = actionView ? "Loading action items…" : "Loading meetings…";
  results.ariaBusy = "true";
  if (searchAvailableAt > Date.now()) {
    $("#status").textContent = "Waiting for the library…";
    clearTimeout(searchTimer);
    searchTimer = setTimeout(() => list(offset), searchAvailableAt - Date.now());
    return;
  }
  try {
    const page = actionView
      ? await load("actions", { offset, ...filters }, controller.signal)
      : await load("list", { query: input.value, offset, ...filters }, controller.signal);
    if (controller.signal.aborted) return;
    results.ariaBusy = "false";
    if (!offset) {
      results.replaceChildren();
      lastDay = null;
      lastMeeting = null;
      $("nav").scrollTop = 0;
    }
    const previousCount = results.querySelectorAll("a").length;
    const rows = actionView ? page.actionItems : page.meetings;
    rows.forEach(actionView ? addAction : addRow);
    nextOffset = page.nextOffset;
    $("#more").hidden = nextOffset === null;
    $("#status").textContent = "";
    const count = previousCount + rows.length;
    const noun = actionView ? "action item" : "meeting";
    $("#result-count").textContent = count ? `${count} ${noun}${count === 1 ? "" : "s"} shown${nextOffset === null ? "" : ". More available."}` : "";
    if (!results.childElementCount) {
      $("#status").textContent = Object.keys(filters).length ? "No matches. Try clearing filters."
        : actionView ? "No synced action items yet. This view only shows items uploaded with a meeting, not tasks mentioned in notes or transcripts."
        : input.value.trim() ? "No matches. Try another word."
        : "No meetings yet. Upload a meeting from your Mac or iPhone to see it here.";
    }
    if (location.hash) markSelection();
    if (offset) {
      results.querySelectorAll("a")[previousCount]?.focus();
    } else if (openFirst && results.querySelector("a") && document.activeElement === input) {
      results.querySelector("a").click();
    } else if (!location.hash) {
      select();
    }
    openFirst = false;
  } catch (error) {
    if (controller.signal.aborted) return;
    openFirst = false;
    results.ariaBusy = "false";
    if ([429, 503].includes(error.status)) {
      const seconds = Number(error.headers.get("Retry-After")) || 1;
      searchAvailableAt = Date.now() + Math.min(60, Math.max(1, seconds)) * 1000;
      $("#status").textContent = "Library busy. Try again shortly.";
    } else {
      $("#status").textContent = actionView ? "Can’t load action items." : "Can’t load meetings.";
    }
    $("#retry-list").hidden = false;
    $("#retry-list").onclick = () => list(offset);
  }
}

function notify(message) {
  clearTimeout(noticeTimer);
  $("#link-status").textContent = message;
  noticeTimer = setTimeout(() => $("#link-status").textContent = "", 3000);
}

async function copyText(text, confirmation) {
  const item = current;
  let message;
  try {
    await navigator.clipboard.writeText(text);
    message = confirmation;
  } catch {
    message = "Couldn’t copy to the clipboard";
  }
  if (item !== current) return;
  notify(message);
}

function copyLink(anchor) {
  copyText(`${location.origin}/#${anchor}`, "Private link copied");
}

function switchView(transcript, { target, match } = {}) {
  if (transcript && !$("#words").hasChildNodes()) {
    disposeTranscript = renderTranscript($("#words"), current, { target, match, highlight, copyLink });
  }
  $("#summary").setAttribute("aria-pressed", !transcript);
  $("#transcript").setAttribute("aria-pressed", transcript);
  $("#notes").hidden = transcript;
  $("#words").hidden = !transcript;
  $("#finder").hidden = !transcript || !current.transcript.trim();
  $("#copy").hidden = !(transcript ? current.transcript : current.summary)?.trim();
  $("#copy").setAttribute("aria-label", transcript ? "Copy transcript" : "Copy summary");
  reader.scrollTop = 0;
  const linked = transcript && $("#words .target");
  if (transcript && target && !linked) {
    notify("Linked passage not found");
  }
  const first = transcript
    ? $("#words mark.active") || linked || $("#words mark.primary-hit") || $("#words mark")
    : $("#notes mark");
  if (first && first.getBoundingClientRect().top > reader.clientHeight - 60) {
    first.scrollIntoView({ block: "center" });
  }
}

function clearTranscript() {
  disposeTranscript?.();
  disposeTranscript = undefined;
  $("#words").replaceChildren();
}

function markSelection() {
  const hash = location.hash || (wide.matches && results.querySelector("a")?.hash) || "";
  const active = actionView ? hash : hash.split("/")[0];
  results.querySelectorAll("a").forEach(link => link.setAttribute("aria-current", link.hash === active));
  return hash;
}

function selectAction(index) {
  $("#meeting-details .selected-action")?.classList.remove("selected-action");
  const selected = $(`#meeting-details li[data-action="${index}"]`);
  if (!selected) return notify("Linked action item not found");
  selected.closest("details").open = true;
  selected.classList.add("selected-action");
  const { top, bottom } = selected.getBoundingClientRect();
  if (top < $(".reader-tools").getBoundingClientRect().bottom || bottom > reader.clientHeight - 30) {
    selected.scrollIntoView({ block: "center" });
  }
}

async function select() {
  actions.close();
  reading?.abort();
  const controller = reading = new AbortController();
  const [id, kind, line, timecode] = markSelection().slice(1).split("/");
  document.body.classList.toggle("reading", !!location.hash);
  $("#no-actions").hidden = !!id || !actionView || results.childElementCount > 0
    || Object.keys(filters).length > 0 || results.ariaBusy === "true" || !$("#retry-list").hidden;
  const action = kind === "action" && /^\d{1,3}$/.test(line);
  if (action && current?.id === id && !$("article").hidden) {
    selectAction(line);
    return;
  }
  clearTranscript();
  $("article").hidden = true;
  $("#retry-read").hidden = true;
  $("#notice").textContent = id ? "Opening meeting…" : "";
  reader.ariaBusy = String(!!id);
  reader.scrollTop = 0;
  if (!id) return;
  if (location.hash && (!wide.matches || document.activeElement === input)) reader.focus({ preventScroll: true });
  try {
    const item = await load("read", { id }, controller.signal);
    if (controller.signal.aborted) return;
    current = item;
    const started = new Date(current.startedAt);
    $("#date").textContent = date.format(started);
    $("h1").textContent = current.title;
    $("#time").textContent = time.format(started);
    $("#duration").textContent = duration(current.durationMs);
    $("#device-icon").setAttribute("href", `#${current.source}`);
    $("#device").textContent = current.source === "mac" ? "Mac" : "iPhone";
    renderDetails($("#meeting-details"), current, copyText);
    $("#notes").innerHTML = current.html;
    highlight($("#notes"));
    const hasSummary = !!current.summary?.trim();
    $("#summary").disabled = !hasSummary;
    $("#summary").title = hasSummary ? "" : "No summary uploaded";
    $("#notice").textContent = "";
    $("article").hidden = false;
    const target = kind === "turn" && /^\d{1,8}$/.test(line) ? { line: Number(line), time: timecode } : null;
    const terms = actionView ? [] : prefixes(input.value);
    const match = transcriptMatch(current, terms) ?? null;
    switchView(!!target || opensTranscript(current, terms, match), { target, match });
    if (action) selectAction(line);
  } catch (error) {
    if (controller.signal.aborted) return;
    $("#notice").textContent = error.status === 404 ? "This meeting is no longer in your library."
      : "Can’t open this meeting.";
    $("#retry-read").hidden = error.status === 404;
  } finally {
    if (!controller.signal.aborted) reader.ariaBusy = "false";
  }
}

function refresh(delay) {
  listing?.abort();
  reading?.abort();
  clearTranscript();
  openFirst = false;
  results.replaceChildren();
  results.ariaBusy = "true";
  reader.ariaBusy = "false";
  for (const node of document.querySelectorAll("#more, #retry-list, #retry-read, #no-actions, article")) node.hidden = true;
  $("#notice").textContent = "";
  $("#status").textContent = "Searching…";
  $("#result-count").textContent = "";
  document.body.classList.remove("reading");
  history.replaceState(null, "", "/");
  clearTimeout(searchTimer);
  searchTimer = setTimeout(() => list(), delay);
}
input.addEventListener("input", () => refresh(180));
function setView(enabled) {
  actionView = enabled;
  $("#meetings-view").setAttribute("aria-pressed", !enabled);
  $("#actions-view").setAttribute("aria-pressed", enabled);
  $(".search").hidden = enabled;
  $("#actions-help").hidden = !enabled;
  const label = enabled ? "Action items" : "Meetings";
  $("nav").setAttribute("aria-label", label);
  $(".back span").textContent = label;
  $("#filter-title").textContent = enabled ? "Filter action items" : "Filter meetings";
}
function showActions(enabled) {
  if (actionView === enabled) return;
  setView(enabled);
  refresh(0);
}
$("#meetings-view").onclick = () => showActions(false);
$("#actions-view").onclick = () => showActions(true);
$("#no-actions button").onclick = () => {
  showActions(false);
  input.focus();
};
setupFilters(value => {
  filters = value;
  refresh(0);
});
const actions = setupMeetingActions({
  post, copyLink,
  refresh() {
    current = undefined;
    $("h1").textContent = "";
    $("#meeting-details").replaceChildren();
    $("#notes").replaceChildren();
    refresh(0);
    $("#filters").focus();
    notify("Synced copy deleted");
  },
});
$("#meeting-options").onclick = () => actions.open(current,
  `${$("#date").textContent} · ${$("#time").textContent} · ${$("#device").textContent}`);
$("#retry-read").onclick = select;
$("#more").onclick = () => list(nextOffset);
$("#summary").onclick = () => switchView(false);
$("#transcript").onclick = () => switchView(true);
$("#copy").onclick = () => $("#words").hidden
  ? copyText(current.summary, "Summary copied")
  : copyText(current.transcript, "Transcript copied");
results.addEventListener("click", event => {
  if (wide.matches && !event.detail && event.target.closest("a")
    && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
    reader.focus({ preventScroll: true });
  }
});
window.addEventListener("keydown", event => {
  if (event.target.closest("dialog, #finder input") || event.isComposing || event.metaKey || event.ctrlKey || event.altKey
    || (event.shiftKey && event.key !== "/")) return;
  if (event.target === input && event.key === "Enter") {
    event.preventDefault();
    const first = results.querySelector("a");
    if (first && first.hash === location.hash) reader.focus({ preventScroll: true });
    else if (first) first.click();
    else openFirst = true;
    return;
  }
  const origin = actionView ? $("#actions-view") : input;
  if (["ArrowDown", "ArrowUp"].includes(event.key) && (event.target === origin || results.contains(event.target))) {
    const links = [...results.querySelectorAll("a")];
    const index = links.indexOf(event.target);
    if (index === -1 && event.key === "ArrowUp") return;
    event.preventDefault();
    if (!index && event.key === "ArrowUp") origin.focus();
    else links[index + (event.key === "ArrowDown" ? 1 : -1)]?.focus();
    return;
  }
  if (event.key === "Escape" && reader.contains(event.target)) {
    if (wide.matches) (results.querySelector('[aria-current="true"]') ?? origin).focus();
    else location.hash = "";
    return;
  }
  if (event.key !== "/" || event.target === input) return;
  event.preventDefault();
  showActions(false);
  if (!wide.matches) {
    location.hash = "";
    document.body.classList.remove("reading");
  }
  input.focus();
});
window.addEventListener("hashchange", () => {
  const previous = results.querySelector('[aria-current="true"]');
  select();
  if (!location.hash && !wide.matches && document.activeElement !== input) {
    (previous ?? (actionView ? $("#actions-view") : input)).focus();
  }
});
window.addEventListener("pageshow", event => { if (event.persisted) location.reload(); });
function setLibraryRole() {
  $("#library").setAttribute("role", wide.matches ? "complementary" : "main");
}
wide.addEventListener("change", () => {
  setLibraryRole();
  if (!location.hash) select();
});
setLibraryRole();
if (location.hash.split("/")[1] === "action") setView(true);
if (location.hash) select();
list();
