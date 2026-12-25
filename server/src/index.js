import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { createApp } from "./app.js";
import { openLibrary } from "./library.js";

const { DATA_DIR = "./data", PORT = "8080", PUBLIC_ORIGIN } = process.env;
process.umask(0o077);
mkdirSync(DATA_DIR, { recursive: true });
const library = openLibrary(join(DATA_DIR, "meetings.sqlite"));
const app = createApp(library, process.env);
const host = PUBLIC_ORIGIN.startsWith("http:") ? "127.0.0.1" : "0.0.0.0";
const server = app.listen(Number(PORT), host, () => console.log("Quilla library listening"));
server.headersTimeout = 15_000;
server.requestTimeout = 90_000;
let stopping = false;
function shutdown() {
  if (stopping) return;
  stopping = true;
  const deadline = setTimeout(() => server.closeAllConnections(), 25_000);
  deadline.unref();
  server.close(() => {
    clearTimeout(deadline);
    library.close();
  });
}
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.on(signal, shutdown);
}
