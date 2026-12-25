export function setupMeetingActions({ post, copyLink, refresh }) {
  const dialog = document.querySelector("#meeting-dialog");
  const title = dialog.querySelector("h2");
  const options = dialog.querySelector("#options");
  const cancel = dialog.querySelector("#cancel-action");
  const confirm = dialog.querySelector("#confirm-delete");
  const warning = dialog.querySelector("#warning");
  const status = dialog.querySelector("#action-status");
  let meeting;

  function close() {
    if (confirm.disabled) return;
    dialog.close();
    dialog.querySelector("#action-meeting").textContent = "";
    dialog.querySelector("#action-date").textContent = "";
    meeting = undefined;
  }

  cancel.onclick = close;
  dialog.oncancel = event => {
    event.preventDefault();
    close();
  };
  dialog.querySelector("#copy-link").onclick = () => {
    copyLink(meeting.id);
    close();
  };
  dialog.querySelector("#remove").onclick = () => {
    title.textContent = "Delete synced copy?";
    options.hidden = true;
    warning.hidden = confirm.hidden = false;
    cancel.textContent = "Cancel";
    dialog.setAttribute("aria-describedby", "action-meeting action-date warning");
    cancel.focus();
    dialog.scrollTop = 0;
  };

  confirm.onclick = async () => {
    if (!meeting || confirm.disabled || confirm.hidden) return;
    const { id, title } = meeting;
    confirm.disabled = cancel.disabled = true;
    confirm.textContent = "Deleting…";
    let response;
    try {
      response = await post("delete", { id, title, confirm: true }, AbortSignal.timeout(15000));
    } catch {
      response = null;
    }
    confirm.disabled = cancel.disabled = false;
    confirm.textContent = "Delete copy";
    if (response?.status === 204) {
      close();
      refresh();
      return;
    }
    warning.hidden = confirm.hidden = true;
    cancel.textContent = "Refresh library";
    status.textContent = response?.status === 409
      ? "This meeting changed or was already removed. Refresh the library before trying again."
      : "Couldn’t confirm deletion. Refresh the library to check whether the copy is still there.";
    cancel.focus();
    cancel.onclick = () => location.reload();
  };

  return {
    close,
    open(item, details) {
      meeting = item;
      title.textContent = "Meeting options";
      dialog.querySelector("#action-meeting").textContent = item.title;
      dialog.querySelector("#action-date").textContent = details;
      dialog.setAttribute("aria-describedby", "action-meeting action-date");
      options.hidden = false;
      warning.hidden = confirm.hidden = true;
      cancel.textContent = "Done";
      cancel.onclick = close;
      status.textContent = "";
      dialog.showModal();
    },
  };
}
