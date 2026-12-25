import { createHash, randomBytes, timingSafeEqual } from "node:crypto";

const hash = value => createHash("sha256").update(value).digest();
const lifetime = 7 * 24 * 60 * 60 * 1000;
const cookieName = "__Host-quilla";
const cookieOptions = { secure: true, httpOnly: true, sameSite: "strict", path: "/" };

export function auth({ OWNER_KEY, DEVICE_TOKENS, LIBRARY_DEVICE_TOKENS, AGENT_TOKENS, OPENAI_API_KEY }) {
  const devices = DEVICE_TOKENS?.split(",") ?? [];
  const readers = LIBRARY_DEVICE_TOKENS?.split(",") ?? [];
  const agents = AGENT_TOKENS?.split(",") ?? [];
  const keys = [OWNER_KEY, ...devices, ...readers, ...agents];
  if (keys.some(key => !key || !/^[\w-]{32,128}$/.test(key)) ||
      new Set(keys).size !== keys.length || keys.includes(OPENAI_API_KEY)) {
    throw new Error("Configure a unique owner key and distinct device/agent tokens (32–128 base64url characters each)");
  }
  const owner = hash(OWNER_KEY);
  const sessions = new Map();
  function session(req) {
    return req.get("cookie")?.match(/(?:^|;\s*)__Host-quilla=([\da-f]{64})(?:;|$)/)?.[1];
  }
  function bearer(tokens, readTokens = []) {
    const allowed = tokens.map(hash);
    const readable = readTokens.map(hash);
    return (req, res, next) => {
      const token = req.get("authorization")?.match(/^Bearer ([\w-]{32,128})$/i)?.[1];
      if (token) {
        const digest = hash(token);
        let write = false, read = false;
        for (const expected of allowed) write = timingSafeEqual(digest, expected) || write;
        for (const expected of readable) read = timingSafeEqual(digest, expected) || read;
        res.locals.libraryReader = read;
        if (write || read) return next();
      }
      res.set("WWW-Authenticate", "Bearer").sendStatus(401);
    };
  }
  return {
    device: bearer(devices, readers),
    reader: (_req, res, next) => res.locals.libraryReader ? next() : res.sendStatus(403),
    agent: bearer(agents),
    signedIn: req => sessions.get(session(req)) > Date.now(),
    login(req, res) {
      const key = req.body?.key;
      if (typeof key !== "string" || !timingSafeEqual(hash(key), owner)) return res.sendStatus(401);
      const id = randomBytes(32).toString("hex");
      if (sessions.size >= 32) sessions.delete(sessions.keys().next().value);
      sessions.set(id, Date.now() + lifetime);
      res.cookie(cookieName, id, { ...cookieOptions, maxAge: lifetime }).sendStatus(204);
    },
    logout(req, res) {
      sessions.delete(session(req));
      res.clearCookie(cookieName, cookieOptions).redirect(303, "/");
    },
  };
}
