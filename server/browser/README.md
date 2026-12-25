Run from `server/` on Node 24 with a local Chromium installation:

```sh
npm ci --ignore-scripts
npm install --no-save --package-lock=false --ignore-scripts playwright-core
CHROME="$(command -v chromium)" node --test browser/library.mjs
```

Optional: set `RENDERS` to a screenshot output directory. The tests use an ephemeral localhost server, synthetic SQLite meetings in memory and a disposable browser profile. No production credentials or external services are used. Playwright is test-only and not part of the deployed dependencies.

The home-screen test asks Chromium to validate installability, not to install anything. It needs a disposable regular browser context because incognito contexts cannot install apps. The three web PNGs are 180, 192 and 512 px Lanczos reductions of the existing iOS `Quilla.png`.

Set `BENCH=1` to measure seven cold transcript switches at 5,000 and 15,000 synthetic turns. This measures synchronous click through forced layout, excluding download, JSON parsing and paint. Each sample reloads the page first.

The same flag also measures seven navigations to an authenticated meeting link with a synthetic 250 ms delay before each list and read request. The reported time ends when the article is unhidden, not when the next frame is painted.
