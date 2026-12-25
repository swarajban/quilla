import { setupFinder } from "./find.js";

const pageSize = 200;

export function transcriptPages(text) {
  const pages = [0];
  let line = 0;
  for (let i = text.indexOf("\n"); i >= 0 && i + 1 < text.length; i = text.indexOf("\n", i + 1)) {
    if (++line % pageSize === 0) pages.push(i + 1);
  }
  return pages;
}

export function turn(line, source) {
  const match = line.match(/^\[(\d+:\d\d(?::\d\d)?)\]\s*/);
  if (!match) return;
  const body = line.slice(match[0].length);
  const label = source === "mac" && body.match(/^([^:\n]{1,80}):\s+/);
  return { time: match[1], speaker: label ? label[1] : "", text: label ? body.slice(label[0].length) : body };
}

export function displayTime(timestamp) {
  const parts = timestamp.split(":");
  if (parts.length === 3 && Number(parts[0]) === 0) parts.shift();
  parts[0] = parts[0].replace(/^0+(?=\d)/, "");
  return parts.join(":");
}

export function renderTranscript(words, item, { target, match, highlight, copyLink }) {
  const { transcript, source, id } = item;
  const pages = transcriptPages(transcript);
  let page = target ? Math.floor(target.line / pageSize) : pages.findLastIndex(start => start <= (match?.index ?? 0));
  if (page >= pages.length) page = 0;
  let plain = false;
  const body = document.createElement("div");
  body.className = "passages";
  const controls = document.createElement("div");
  controls.className = "parts";
  const position = document.createElement("span");
  position.setAttribute("role", "status");

  function button(label, action) {
    const node = document.createElement("button");
    node.textContent = label;
    node.onclick = action;
    return node;
  }

  const previous = button("Previous", () => change(-1));
  const next = button("Next", () => change(1));
  const more = button("Next part →", () => change(1));
  const toggle = button("Full text", () => {
    plain = !plain;
    change(0);
  });
  controls.append(previous, position, next, toggle);
  controls.hidden = pages.length === 1;
  words.replaceChildren(controls, body, more);

  let active;
  const finder = setupFinder(transcript, (offset, length) => {
    active = offset === undefined ? undefined : { offset, length };
    if (active) {
      plain = false;
      page = pages.findLastIndex(start => start <= offset);
    }
    paint();
    if (!words.hidden) body.querySelector("mark.active")?.scrollIntoView({ block: "center" });
  });

  function change(delta) {
    if (delta) {
      finder.reset();
      active = undefined;
    }
    page += delta;
    paint();
    controls.scrollIntoView({ block: "start" });
    if (delta) (next.disabled ? previous : next).focus({ preventScroll: true });
  }

  function append(parent, value, offset) {
    const start = active?.offset - offset;
    if (start >= 0 && start < value.length) {
      const mark = document.createElement("mark");
      mark.className = "active";
      mark.textContent = value.slice(start, start + active.length);
      parent.append(value.slice(0, start), mark, value.slice(start + active.length));
    } else {
      parent.append(value);
    }
  }

  function paint() {
    position.textContent = `${page + 1} / ${pages.length}`;
    previous.disabled = page === 0;
    next.disabled = page === pages.length - 1;
    more.hidden = plain || next.disabled;
    previous.hidden = next.hidden = position.hidden = plain;
    toggle.textContent = plain ? "Show parts" : "Full text";
    if (plain || !transcript.trim()) {
      body.replaceChildren();
      append(body, plain ? transcript : "No transcript was uploaded.", 0);
    } else {
      const fragment = document.createDocumentFragment();
      let offset = pages[page];
      const lines = transcript.slice(offset, pages[page + 1]).split("\n");
      for (const [index, line] of lines.entries()) {
        const parsed = turn(line, source);
        if (parsed) {
          const number = page * pageSize + index;
          const anchor = `${id}/turn/${number}/${parsed.time}`;
          const stamp = button(displayTime(parsed.time), () => copyLink(anchor));
          stamp.className = "stamp";
          stamp.title = `Copy private link to ${stamp.textContent}`;
          stamp.setAttribute("aria-label", stamp.title);
          const block = document.createElement("div");
          block.className = "turn";
          if (number === target?.line && parsed.time === target.time) block.classList.add("target");
          const speaker = document.createElement("strong");
          speaker.textContent = parsed.speaker;
          const text = document.createElement("p");
          const textOffset = offset + line.length - parsed.text.length;
          if (active?.offset >= offset && active.offset < textOffset) {
            const label = !parsed.speaker || active.offset < offset + parsed.time.length + 2 ? stamp : speaker;
            const mark = document.createElement("mark");
            mark.className = "active";
            mark.textContent = label.textContent;
            label.replaceChildren(mark);
          }
          append(text, parsed.text, textOffset);
          block.append(stamp, speaker, text);
          fragment.append(block);
        } else if (line || index < lines.length - 1) {
          append(fragment, `${line}\n`, offset);
        }
        offset += line.length + 1;
      }
      body.replaceChildren(fragment);
    }
    if (!active) highlight(body, match?.key);
  }
  paint();
  return finder.dispose;
}
