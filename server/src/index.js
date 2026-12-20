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
for (const signal of ["SIGTERM", "SIGINT"]) {
  process.once(signal, () => server.close(() => library.close()));
}
