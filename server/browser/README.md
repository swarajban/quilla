Run from `server/` on Node 24 with a local Chromium installation:

```sh
npm ci --ignore-scripts
npm install --no-save --package-lock=false --ignore-scripts playwright-core
CHROME="$(command -v chromium)" node --test browser/library.mjs
```

Optional: set `RENDERS` to a screenshot output directory. The tests use an ephemeral localhost server, synthetic SQLite meetings in memory and a disposable browser profile. No production credentials or external services are used. Playwright is test-only and not part of the deployed dependencies.
