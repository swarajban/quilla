# Upgrade and rollback: one Fly Machine, one SQLite volume

Owner-operated procedure, **not** a deployment hook. Run only during an approved maintenance window from an authenticated, trusted hosted environment. Builds, snapshots and storage may incur charges. Do not create a second app or Machine, initialize a new volume, scale out, or run two writers. Expect a brief interruption.

## 1. Before touching production

Use the `server/` directory of a clean, reviewed revision. Run `npm ci --ignore-scripts && npm test` on Node 24.15+ with synthetic data only. Confirm a private, current copy of the existing secret values and the previous release’s `fly.toml` is available for rollback. Keep all secret files mode 600 **outside** the checkout. Do not put tokens in command arguments, URLs, logs or screenshots.

```sh
APP='<existing-app>'
ORIGIN='https://<canonical-host>'
fly status --app "$APP"
fly volumes list --app "$APP"
fly releases --app "$APP" --image
```

Record the **currently running** image reference, region, Machine ID, volume ID and release, not just the newest build. Stop if the expected `library` volume is not mounted at `/data`, another deployment or staged secret change is pending, disk space is tight, or an upload, export or provider operation is in progress. Do not interrupt a recording to deploy.

Pause client writes. Verify an independent encrypted backup with a tested restore. Capture a fresh snapshot of the entire volume, including the WAL, and verify it completed before continuing. A copy of a live `.sqlite` file alone is not a backup.

```sh
VOLUME='<existing-volume-id>'
fly volumes snapshots create "$VOLUME" --app "$APP"
fly volumes snapshots list "$VOLUME" --app "$APP"
```

## 2. Deploy server first

Keep current secrets for the initial rollout. Check that the deployment config preserves the existing region, mount, port and Machine resources. Use Docker on the trusted hosted builder, not a personal computer.

```sh
fly deploy --app "$APP" --ha=false --local-only
fly status --app "$APP"
fly volumes list --app "$APP"
curl --fail --silent --show-error "$ORIGIN/healthz"
```

Check that the expected volume is still attached to exactly one Machine, health checks pass and restarts are not recurring. `/healthz` proves HTTP liveness, **not** data integrity. Privately sign in at the canonical HTTPS origin, verify the library is present, search and open an expected record without editing it, then sign out. If MCP was already configured, check tool discovery with the existing read-only connection. Do not send content to a provider for a smoke test. If data appears missing, **stop writes** and check the mount before doing anything else.

Startup adds tables and triggers, without rewriting old records or rebuilding their index. No backfill or client resync is needed. New PATCH and device-read routes are unavailable on older images. Do not work around a 404 by reuploading past meetings.

## 3. Optional features, separately

No changes are needed to keep current device tokens write-only and sign out browsers on restart. Enable only what the owner explicitly wants:

- To browse on one trusted phone, move its token from `DEVICE_TOKENS` to `LIBRARY_DEVICE_TOKENS`. Keep every other token in its original role. An overlap or empty variable prevents boot.
- For browser sign-in across restarts, set `PERSIST_SESSIONS=1`. Leave it unset for in-memory sessions.

When changing roles, stage all affected lists together. Import replaces a named variable’s entire value, **not** individual entries; it does not remove omitted variables. Stage an unset only for a list that will become empty. Deploy the **same verified new image**, then repeat the checks above. Confirm the phone can browse only after opt-in.

```sh
fly secrets import --app "$APP" --stage < /private/path/changed-values.env
# Only if the original write-only list is now empty:
# fly secrets unset --app "$APP" --stage DEVICE_TOKENS
fly deploy --app "$APP" --ha=false --image '<verified-new-image>'
```

## 4. Roll back code, not data

If the new image is unhealthy or the library checks fail, keep clients paused. Use the **previous release’s config** and the saved image reference. If secrets changed, first stage the old values, removing only variables introduced during the upgrade. Never reinstate a revoked credential. Older servers cannot read `LIBRARY_DEVICE_TOKENS`, so restore the phone to its original write-only list if applicable.

```sh
# Only for changed configuration; adapt to the exact previous variable set:
# fly secrets import --app "$APP" --stage < /private/path/previous-values.env
# fly secrets unset --app "$APP" --stage LIBRARY_DEVICE_TOKENS PERSIST_SESSIONS
fly deploy --app "$APP" --ha=false --config /private/path/previous-fly.toml \
  --image '<previous-running-image>' --rollback
fly status --app "$APP"
fly volumes list --app "$APP"
curl --fail --silent --show-error "$ORIGIN/healthz"
```

Repeat the private sign-in and library checks before resuming writes. Do not drop new tables. Old seven-column PUTs remain compatible but, like any full replacement, clear optional notes and action items for that ID. Keep clients using the new fields paused while running old code. Before returning to a version with persistent sessions, boot once with persistence disabled or rotate the owner key to invalidate stale sessions.

An image rollback does **not** undo writes or deletions. If storage is damaged or attached incorrectly, stop here: preserve the original volume and any later writes. Restoring a snapshot to a **separate** volume and reconciling later changes requires an explicit recovery decision. Never overwrite the only copy.

CLI references: [releases](https://fly.io/docs/flyctl/releases/), [deploy](https://fly.io/docs/flyctl/deploy/), [snapshots](https://fly.io/docs/flyctl/volumes-snapshots-create/), [staged secrets](https://fly.io/docs/flyctl/secrets-import/).
