const form = document.querySelector("form");
form.addEventListener("submit", async event => {
  event.preventDefault();
  const error = form.querySelector("[role=alert]");
  try {
    const result = await fetch("/owner/login", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ key: form.elements.key.value }),
    });
    if (result.ok) return location.reload();
    error.textContent = "Couldn’t sign in. Check your owner key.";
  } catch {
    error.textContent = "Can’t reach your library. Try again.";
  }
});
