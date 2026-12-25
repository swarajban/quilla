function midnight(value, nextDay = false) {
  const date = new Date(`${value}T00:00:00`);
  if (nextDay) date.setDate(date.getDate() + 1);
  return date;
}

export function listFilters({ source, start, end }) {
  const filters = {};
  if (source) filters.source = source;
  if (start) filters.from = midnight(start).toISOString();
  if (end && end !== "9999-12-31") filters.before = midnight(end, true).toISOString();
  return filters;
}

export function setupFilters(refresh) {
  const dialog = document.querySelector("#filter-dialog");
  const form = dialog.querySelector("form");
  const { source, start, end } = form.elements;
  const open = document.querySelector("#filters");
  const active = document.querySelector("#active-filters");
  let applied = { source: "", start: "", end: "" };
  const date = new Intl.DateTimeFormat("en", { dateStyle: "medium" });

  function apply() {
    applied = { source: source.value, start: start.value, end: end.value };
    const labels = [];
    if (source.value) labels.push(source.selectedOptions[0].textContent);
    if (start.value && end.value) labels.push(date.formatRange(midnight(start.value), midnight(end.value)));
    else if (start.value) labels.push(`From ${date.format(midnight(start.value))}`);
    else if (end.value) labels.push(`Through ${date.format(midnight(end.value))}`);
    active.hidden = !labels.length;
    open.toggleAttribute("data-active", !!labels.length);
    active.querySelector("span").textContent = labels.join(" · ");
    refresh(listFilters(applied));
  }

  open.onclick = () => {
    source.value = applied.source;
    start.value = applied.start;
    end.value = applied.end;
    end.setCustomValidity("");
    dialog.showModal();
  };
  active.querySelector("button").onclick = () => {
    form.reset();
    open.focus();
    apply();
  };
  dialog.querySelector("#cancel-filters").onclick = () => dialog.close();
  form.oninput = form.onreset = () => end.setCustomValidity("");
  form.onsubmit = event => {
    event.preventDefault();
    if (start.value && end.value && end.value < start.value) {
      end.setCustomValidity("Choose a date on or after the start date.");
      end.reportValidity();
      return;
    }
    dialog.close();
    apply();
  };
}
