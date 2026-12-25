export function visibleNotes(notes = "") {
  if (!notes?.includes("<!--")) return notes ?? "";
  let fence;
  return notes.replace(/[^\r\n]+/g, line => {
    const marker = line.match(/^[ \t]*(`{3,}|~{3,})(.*)$/);
    if (fence) {
      if (marker && marker[1].startsWith(fence) && !marker[2].trim()) fence = undefined;
      return line;
    }
    if (marker) {
      fence = marker[1];
      return line;
    }
    return line.replace(/ ?<!-- (?:\d+:)?\d{1,2}:\d{2} -->$/, "");
  });
}

export function attribution({ owner, due }) {
  return [owner, due && `Due ${due}`].filter(Boolean).join(" · ");
}

export function copyableActions(actions) {
  return actions.map(action => {
    const details = attribution(action);
    return `- ${action.text}${details ? ` (${details})` : ""}`;
  }).join("\n");
}

export function renderDetails(container, meeting, copyText) {
  const actions = meeting.actionItems ?? [];
  const notes = visibleNotes(meeting.notes);
  container.replaceChildren();

  function add(label, content, text) {
    const group = document.createElement("details");
    const heading = document.createElement("summary");
    heading.textContent = label;
    const copy = document.createElement("button");
    copy.textContent = `Copy ${label.toLowerCase()}`;
    copy.onclick = () => copyText(text, `${label} copied`);
    group.append(heading, content, copy);
    group.open = !meeting.summary?.trim() && !meeting.transcript.trim();
    container.append(group);
    return heading;
  }

  if (actions.length) {
    const list = document.createElement("ul");
    for (const [index, action] of actions.entries()) {
      const row = document.createElement("li");
      row.dataset.action = index;
      row.textContent = action.text;
      const details = attribution(action);
      if (details) {
        const byline = document.createElement("small");
        byline.textContent = details;
        row.append(byline);
      }
      list.append(row);
    }
    const heading = add("Action items", list, copyableActions(actions));
    const count = document.createElement("span");
    count.textContent = actions.length;
    heading.append(count);
  }
  if (notes.trim()) {
    const body = document.createElement("p");
    body.textContent = notes;
    add("Notes", body, notes);
  }
}
