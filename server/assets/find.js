export function findMatches(text, query) {
  const offsets = [];
  if (!query) return { offsets, limited: false };
  const literal = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"), "giu");
  for (const match of text.matchAll(literal)) {
    if (offsets.length === 10000) return { offsets, limited: true };
    offsets.push(match.index);
  }
  return { offsets, limited: false };
}

export function setupFinder(text, show) {
  const finder = document.querySelector("#finder");
  const input = finder.querySelector("input");
  const status = finder.querySelector("span");
  const [previous, next] = finder.querySelectorAll("button");
  let timer, index, offsets, limited;

  function step(delta) {
    if (!offsets.length) return;
    index = (index + delta + offsets.length) % offsets.length;
    status.textContent = `${index + 1} / ${offsets.length}${limited ? "+" : ""}`;
    show(offsets[index], input.value.length);
  }

  function search() {
    clearTimeout(timer);
    timer = null;
    ({ offsets, limited } = findMatches(text, input.value));
    previous.disabled = next.disabled = offsets.length < 2;
    index = 0;
    if (offsets.length) step(0);
    else {
      status.textContent = input.value ? "No matches" : "";
      show();
    }
  }

  function reset() {
    clearTimeout(timer);
    timer = null;
    offsets = [];
    input.value = status.textContent = "";
    previous.disabled = next.disabled = true;
  }
  reset();
  previous.onclick = () => step(-1);
  next.onclick = () => step(1);
  input.oninput = () => {
    clearTimeout(timer);
    previous.disabled = next.disabled = true;
    status.textContent = "";
    timer = setTimeout(search, 120);
  };
  input.onkeydown = event => {
    if (event.isComposing) return;
    if (event.key === "Enter") {
      event.preventDefault();
      if (timer) search();
      else step(event.shiftKey ? -1 : 1);
    } else if (event.key === "Escape") {
      event.preventDefault();
      if (input.value) {
        reset();
        show();
      } else document.querySelector("#transcript").focus();
    }
  };
  return {
    reset,
    dispose() {
      reset();
      previous.onclick = next.onclick = input.oninput = input.onkeydown = null;
    },
  };
}
