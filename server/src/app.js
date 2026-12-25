import express from "express";
import MarkdownIt from "markdown-it";
import { fileURLToPath } from "node:url";
import { z } from "zod";
import { auth } from "./auth.js";
import { downloadLibrary } from "./export.js";
import { filters, meeting, meetingId, pagination, query } from "./library.js";
import { mcp } from "./mcp.js";
import { openAI } from "./openai.js";

const file = path => fileURLToPath(new URL(`../${path}`, import.meta.url));
const files = { root: file(".") };
const markdown = new MarkdownIt({ html: false, linkify: false })
  .disable(["image", "link", "autolink", "reference"]);
const json = express.json({ limit: "8mb", inflate: false });
const smallJson = express.json({ limit: "16kb", inflate: false });
const search = z.strictObject({ query: query.default(""), ...pagination, ...filters });
const actions = search.omit({ query: true });
const read = z.strictObject({ id: meetingId });
const deletion = read.extend({ title: z.string().min(1).max(500), confirm: z.literal(true) });
const rename = meeting.pick({ title: true });

export function createApp(library, env, request = fetch) {
  const origin = new URL(env.PUBLIC_ORIGIN);
  const local = ["localhost", "127.0.0.1"].includes(origin.hostname) && !env.FLY_APP_NAME;
  if (origin.origin !== env.PUBLIC_ORIGIN || !(origin.protocol === "https:" || (local && origin.protocol === "http:"))) {
    throw new Error("PUBLIC_ORIGIN must be a canonical HTTPS origin (no trailing slash)");
  }
  const access = auth(env, library);
  const ai = openAI(env.OPENAI_API_KEY, request);
  const app = express();
  app.disable("x-powered-by");
  app.disable("etag");
  app.use((req, res, next) => {
    res.set({
      "Cache-Control": "no-store",
      "Referrer-Policy": "same-origin",
      "X-Content-Type-Options": "nosniff",
      "X-Frame-Options": "DENY",
      "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
      "Cross-Origin-Resource-Policy": "same-origin",
      "Cross-Origin-Opener-Policy": "same-origin",
      "X-Robots-Tag": "noindex, nofollow",
      "Content-Security-Policy": "default-src 'self'; object-src 'none'; base-uri 'none'; form-action 'self'; frame-ancestors 'none'",
    });
    if (origin.protocol === "https:") res.set("Strict-Transport-Security", "max-age=31536000");
    if (req.get("origin") && req.get("origin") !== origin.origin) return res.sendStatus(403);
    next();
  });
  app.get("/healthz", (_req, res) => res.sendStatus(200));
  app.use("/assets", express.static(file("assets")));
  for (const font of ["dm-sans", "newsreader"]) {
    const path = `node_modules/@fontsource-variable/${font}`;
    app.get(`/assets/${font}.woff2`, (_req, res) =>
      res.set("Cache-Control", "public, max-age=604800").sendFile(`${path}/files/${font}-latin-wght-normal.woff2`, files));
    app.get(`/assets/${font}-license`, (_req, res) => res.sendFile(`${path}/LICENSE`, files));
  }

  app.get("/", (req, res) => res.sendFile(access.signedIn(req) ? "library.html" : "login.html", files));
  app.use("/owner", (req, res, next) => {
    if (req.get("origin") !== origin.origin) return res.sendStatus(403);
    next();
  });
  app.post("/owner/login", smallJson, access.login);
  app.post("/owner/logout", access.logout);
  app.use("/owner", (req, res, next) => access.signedIn(req) ? next() : res.sendStatus(401));
  async function listMeetings(req, res) {
    const args = search.safeParse(req.body);
    if (!args.success) return res.sendStatus(400);
    const controller = new AbortController();
    const cancel = () => controller.abort();
    res.once("close", cancel);
    try {
      const page = await library.search(args.data, controller.signal);
      if (!res.destroyed) res.json(page);
    } catch (error) {
      if (!controller.signal.aborted) throw error;
    } finally {
      res.off("close", cancel);
    }
  }
  function readMeeting(req, res) {
    const args = read.safeParse(req.body);
    if (!args.success) return res.sendStatus(400);
    const item = library.read(args.data.id);
    if (!item) return res.sendStatus(404);
    if (!res.locals.libraryReader) item.html = item.summary ? markdown.render(item.summary) : "";
    res.json(item);
  }
  app.post("/owner/list", smallJson, listMeetings);
  app.post("/owner/actions", smallJson, (req, res) => {
    const args = actions.safeParse(req.body);
    if (!args.success) return res.sendStatus(400);
    res.json(library.actions(args.data));
  });
  app.post("/owner/export", smallJson, downloadLibrary(library));
  app.post("/owner/read", smallJson, readMeeting);
  app.post("/owner/delete", smallJson, (req, res) => {
    const args = deletion.safeParse(req.body);
    if (!args.success) return res.sendStatus(400);
    res.sendStatus(library.remove(args.data.id, args.data.title) ? 204 : 409);
  });

  app.use("/api", access.device);
  app.post("/api/list", access.reader, smallJson, listMeetings);
  app.post("/api/read", access.reader, smallJson, readMeeting);
  app.patch("/api/meetings/:id", smallJson, (req, res) => {
    const id = meetingId.safeParse(req.params.id);
    const data = rename.safeParse(req.body);
    if (!id.success || !data.success) return res.sendStatus(400);
    library.rename(id.data, data.data.title);
    res.sendStatus(204);
  });
  app.put("/api/meetings/:id", json, (req, res) => {
    const id = meetingId.safeParse(req.params.id);
    const data = meeting.safeParse(req.body);
    if (!id.success || !data.success) return res.status(400).json({ error: "Invalid meeting" });
    library.save(id.data, data.data);
    res.sendStatus(204);
  });
  app.post("/api/realtime-token", smallJson, ai.realtime);
  app.post("/api/summarize", express.json({ limit: "3mb", inflate: false }), ai.summarize);
  app.all("/mcp", access.agent, smallJson, (req, res, next) => {
    if (req.method !== "POST") return res.set("Allow", "POST").sendStatus(405);
    next();
  }, mcp(library));
  app.use((_req, res) => res.sendStatus(404));
  app.use((err, _req, res, _next) => {
    if (res.headersSent) return res.end();
    if (err.status === 503) return res.set("Retry-After", "1").sendStatus(503);
    res.sendStatus(err.status >= 400 && err.status < 500 ? err.status : 500);
  });
  return app;
}
