# Production deploy (Contabo VPS)

Production runs on the Contabo VPS (`vmi3606088`) from a detached git checkout of this repo in `/home/marcelo/dev/private/cursor-sync-app-prod`, as the user `marcelo` (member of the `docker` group, no sudo). Images are built on the VPS with `docker compose -p cursor-sync-prod -f docker-compose.prod.yml build`. The host nginx (not managed here) proxies:

| Public host (behind Cloudflare) | Host nginx upstream | Compose service | Container port |
| --- | --- | --- | --- |
| `https://cursor-sync.com` | `127.0.0.1:3110` | `web` (nginx serving the Vite build) | 80 |
| `https://api.cursor-sync.com` | `127.0.0.1:8110` | `api` (Node) | 8100 |

The compose project is `cursor-sync-prod` (containers `cursor-sync-prod-postgres-1`, `cursor-sync-prod-api-1`, `cursor-sync-prod-web-1`). Every compose call in the deploy uses `docker compose -p cursor-sync-prod -f docker-compose.prod.yml`. The same VPS runs unrelated services (pagaeu, Evolution API). The deploy only builds and recreates the `api` and `web` services of this compose project (`--no-deps`). It only reads from `postgres` (`exec -T pg_dump`, `exec -T psql`) and never restarts or recreates it. It never runs `down`, `restart`, `rm` or `--remove-orphans`, and it never touches the host nginx or other containers. Nothing needs a TTY or sudo.

At the time of writing, production `HEAD` is `c126503` and `origin/main` in the prod clone is `7b3e37c`. The untracked `.env`, `docker-compose.prod.yml` and `certs/` live in the prod dir and are never modified by git operations.

## Contract

| Who | What |
| --- | --- |
| GitHub Actions (`.github/workflows/deploy-prod.yml`) | Deploys `github.sha` of a run on `main`, runs the gates, waits for approval of the `production-contabo` environment, then runs exactly one remote command (below). Afterwards it maps the exit code to a message, runs the public smoke test and writes the job summary. |
| DevOps wrapper `/home/marcelo/.local/bin/cursor-sync-deploy` (owned by DevOps, **not in this repo**) | SSH forced command for the deploy key (`command="...",restrict`). Parses `deploy <40-hex sha>`, takes its own `flock`, `cd`s to the prod dir, records `PREV_SHA=$(git rev-parse HEAD)`, runs `git fetch origin main`, verifies the SHA is on `origin/main` and contains `scripts/deploy-prod.sh`, runs `git checkout --detach <sha>`, then `exec env PREV_SHA=... DEPLOY_SHA=<sha> DEPLOY_LOG=... bash scripts/deploy-prod.sh <sha>`. |
| `scripts/deploy-prod.sh <sha>` (this repo, at the target commit) | Contract checks, preflight (including the migration plan), backup, rollback tags, `GIT_SHA` in `.env`, guarded `db/init` files, build, `up`, health gate. On any failure after its contract checks, it rolls back. It never fetches or checks out the target itself. |

The exact remote command:

```bash
ssh -i "$RUNNER_TEMP/contabo-ssh/id_deploy" -p "$CONTABO_PORT" -o UserKnownHostsFile="$RUNNER_TEMP/contabo-ssh/known_hosts" -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes -o BatchMode=yes "$CONTABO_USER@$CONTABO_HOST" "deploy $TARGET_SHA"
```

`TARGET_SHA` is the full 40-hex `github.sha`. The wrapper rejects a short SHA.

### Exit codes

The workflow reports the SSH exit code and its message in the job summary and as an error annotation. The ranges do not overlap: `deploy-prod.sh` only ever exits `0`, `1`, `3`, `10` or `11` (its `EXIT` trap normalizes every other status), the wrapper uses `64`, `65`, `66` and `75`, and `ssh` itself uses `255`.

| Code | Source | Meaning | State afterwards |
| --- | --- | --- | --- |
| `0` | `deploy-prod.sh` | Deployed and healthy. | Target live. |
| `1` | `deploy-prod.sh` | Failed in preflight, the migration plan or a deploy step; automatic rollback succeeded. | Checkout, `.env` and containers back on `PREV_SHA`. Applied `db/init` files are not reverted. |
| `3` | `deploy-prod.sh` | Failed and the automatic rollback also failed. | Manual intervention required (see [Manual rollback](#manual-rollback)). |
| `10` | `deploy-prod.sh` | Refused its inputs before any change: invalid settings, bad argument, `DEPLOY_SHA` missing or different, `PREV_SHA` invalid, `HEAD != DEPLOY_SHA`, compose file or `.env` missing. | Nothing changed by the script. The wrapper's checkout of the target remains. |
| `11` | `deploy-prod.sh` | Another `deploy-prod.sh` holds `~/.cursor-sync-deploy-prod.lock`. | Nothing changed by the script. |
| `64` | wrapper | Bad command (not `deploy <40-hex sha>`). | Nothing changed. |
| `65` | wrapper | SHA unknown or not on `origin/main`. | Nothing changed. |
| `66` | wrapper | `scripts/deploy-prod.sh` missing at that SHA. | Nothing changed. |
| `75` | wrapper | Wrapper lock busy. | Nothing changed. |
| `255` | `ssh` | Connection, authentication or host key verification failed. | Nothing ran. |
| other | unknown | Unexpected. | Inspect the log. |

### Workflow

- **Triggers:** `push` to `main` and `workflow_dispatch` without inputs. Every job is skipped unless the run is on `refs/heads/main`, so a dispatch from any other branch deploys nothing. There is no SHA input; the target is always `github.sha`.
- **Target validation:** `resolve` requires `^[0-9a-f]{40}$`, an existing commit and ancestry of `origin/main`. The `deploy` job checks the 40-hex format again right before it calls `ssh`.
- **Gates (`needs`):**
  - `api-tests`: the reusable `api-tests.yml` at the target SHA.
  - `web-build`: `npm run build -w @cursor-sync/web` (`tsc -b && vite build`) with `VITE_API_URL=https://api.cursor-sync.com`.
- **Deploy job settings:**
  - `environment: production-contabo` (Marcelo is the required reviewer, only `main` may deploy), `concurrency: deploy-prod` (never cancelled), `permissions: contents: read`, and `timeout-minutes` on every job.
  - All actions are pinned to commit SHAs.
- **SSH:**
  - The key and known_hosts secrets are written to mode-600 files under `$RUNNER_TEMP` and deleted at the end of the job.
  - The command is exactly the one above, with stdin from `/dev/null`.
  - The workflow never runs `ssh-keyscan`, never uses `scp`, and sends no other command.
- **Result:**
  - The workflow prints the server output and maps the exit code (table above) to the `message` output.
  - It reads `DEPLOY_OUTPUT key=value` lines, runs the public smoke test, and writes the job summary (exit code, message, SHAs, bundles, migrations applied and skipped, backup path, rollback, smoke result, server log path).
  - The public smoke test goes through Cloudflare. It checks that `/health` reports the new short SHA, that the site serves the newly built `index-*.js`, and that the response has the CSP header and CSP meta tag.

### Reference wrapper (reference only, DevOps owns the real one)

This copy is **reference only**. It shows the behaviour `deploy-prod.sh` relies on. It is not installed from this repo; the real wrapper is DevOps-owned at `/home/marcelo/.local/bin/cursor-sync-deploy`.

<!-- reference-wrapper:begin -->
```bash
#!/usr/bin/env bash
# REFERENCE ONLY: DevOps owns the real wrapper at /home/marcelo/.local/bin/cursor-sync-deploy; this copy is not installed from the repo.
set -euo pipefail
readonly PROD_DIR=/home/marcelo/dev/private/cursor-sync-app-prod
readonly LOCK_FILE=/home/marcelo/.cursor-sync-deploy-wrapper.lock

request=${SSH_ORIGINAL_COMMAND:-}
if [[ ! $request =~ ^deploy\ ([0-9a-f]{40})$ ]]; then
  echo "rejected: expected 'deploy <40-hex sha>'" >&2
  exit 64
fi
sha=${BASH_REMATCH[1]}

exec 9>>"$LOCK_FILE"
flock -n 9 || { echo "another deploy is running" >&2; exit 75; }

cd "$PROD_DIR"
PREV_SHA=$(git rev-parse HEAD)
git fetch --quiet origin main
if ! git cat-file -e "$sha^{commit}" 2>/dev/null || ! git merge-base --is-ancestor "$sha" origin/main; then
  echo "rejected: $sha is unknown or not on origin/main" >&2
  exit 65
fi
if ! git cat-file -e "$sha:scripts/deploy-prod.sh" 2>/dev/null; then
  echo "rejected: $sha has no scripts/deploy-prod.sh" >&2
  exit 66
fi
git checkout --quiet --detach "$sha"
mkdir -p "$HOME/deploy-logs"
DEPLOY_LOG="$HOME/deploy-logs/$(date -u +%Y%m%dT%H%M%SZ)-${sha:0:7}.log"
exec env PREV_SHA="$PREV_SHA" DEPLOY_SHA="$sha" DEPLOY_LOG="$DEPLOY_LOG" bash scripts/deploy-prod.sh "$sha"
```
<!-- reference-wrapper:end -->

The `scripts/deploy-prod.sh` existence check (exit `66`) matters. Without it, a SHA that predates this pipeline (for example the current production commit `c126503`) would be checked out and then `exec` would fail, leaving the checkout moved with no rollback.

## What `scripts/deploy-prod.sh <sha>` does

It assumes:

- cwd is the prod dir.
- `HEAD` is `<sha>`.
- `DEPLOY_SHA` equals `<sha>`, `PREV_SHA` is the previous `HEAD`, and `DEPLOY_LOG` (optional) is an absolute log path.
- The untracked `docker-compose.prod.yml`, `.env` and `certs/` are present.

| Step | Detail | On failure |
| --- | --- | --- |
| Contract checks | Settings are valid (`DEPLOY_LOG` absolute if set). `<sha>` is 40-hex. `DEPLOY_SHA == <sha>`. `PREV_SHA` is 40-hex and a commit in the checkout. `HEAD == DEPLOY_SHA`. `docker-compose.prod.yml` and `.env` exist. Then a non-blocking `flock` on `~/.cursor-sync-deploy-prod.lock`, a different file from the wrapper's lock. | Exit `10` (or `11` for the lock). Nothing is changed and no rollback runs, because the inputs cannot be trusted. |
| Logging | Every line is timestamped (UTC) and appended to `DEPLOY_LOG` when the wrapper sets it, otherwise to `~/deploy-logs/<ts>-deploy-<pid>.log`, and written to the SSH session. No `set -x`, and `.env` is never printed. | n/a |
| Preflight | Checks:<br>- required commands and `docker compose`<br>- free space (`MIN_FREE_MB`) on the prod dir, `~/backups` and the Docker root<br>- no local modifications to tracked files<br>- exactly one running `postgres`, `api` and `web` container in project `cursor-sync-prod`, named `cursor-sync-prod-<service>-1`, whose `com.docker.compose.project.working_dir` label is the prod dir (proves prod was started with this project name and compose file)<br>- the running `api`/`web` image references appear in `docker compose config --images` (so rollback tags re-point what compose actually uses)<br>- `api:8100` and `web:80` published on exactly `127.0.0.1:8110` and `127.0.0.1:3110`<br>- current `/health` is `ok` (records the old `gitSha`)<br>- current served bundle<br>- the migration plan (see [db/init files](#dbinit-files)), using read-only prechecks | Rollback (only the checkout of `PREV_SHA`, no container is touched), exit `1`. |
| Backup | `mkdir -p ~/backups`. `pg_dump --format=custom --compress=0` via `docker compose exec -T postgres`, gzip, verified with `gzip -t` and `pg_restore --list`. Copies of `.env`, `docker-compose.prod.yml` and a `deploy-info` file go into `~/backups/cursor-sync-prod-<UTC ts>-<prev short>/` (mode 700). Only the newest `BACKUP_KEEP` directories matching that name pattern are pruned; other files in `~/backups` are never touched. | Rollback, exit `1`. |
| Rollback tags | `docker tag <running image id> <repo>:rollback-$PREV_SHA` for `api` and `web`. | Rollback, exit `1`. |
| `.env` | Sets `GIT_SHA=<short sha>` atomically (temp file in the same directory, same mode, `mv`). | `.env` restored from the backup copy. |
| db/init | Each file the plan selected, in byte order, through `psql -X -q -v ON_ERROR_STOP=1 --single-transaction`, preceded by `SET lock_timeout = '15s'`. After each file its precheck must find every object. | Rollback, exit `1`. A failing file leaves no partial objects (single transaction). Files that already succeeded are not reverted. |
| Build | `docker compose -p cursor-sync-prod -f docker-compose.prod.yml build api web`. Reads the bundle name from the built image (`docker run --rm --network none --entrypoint cat ... index.html`). | Rollback tags re-applied, then `up -d --no-deps --no-build api web`, exit `1`. |
| Up | `docker compose -p cursor-sync-prod -f docker-compose.prod.yml up -d --no-deps --no-build api web`. | Rollback with `--force-recreate`, exit `1`. |
| Health gate | Polls `127.0.0.1:8110/health` until `status=ok` and `gitSha=<short sha>`, and `127.0.0.1:3110/` until it serves the bundle from the new image, both within `HEALTH_TIMEOUT_SECONDS`. Then checks that both containers run the freshly built image IDs. | Rollback, then waits for the old `gitSha` and old bundle, exit `1`. |
| Prune | Keeps the newest `ROLLBACK_IMAGE_KEEP` `rollback-*` tags per image (never the one just created) and runs `docker image prune --force --filter label=com.docker.compose.project=cursor-sync-prod`, which only removes dangling images of this project. A failure here is logged and does not fail the deploy. | n/a |

The rollback, in this order (each step only if the deploy got that far):

1. `git checkout --detach $PREV_SHA`.
2. Restore `.env` from the backup.
3. Re-apply the rollback tags (`docker tag <repo>:rollback-$PREV_SHA <ref>`).
4. `docker compose -p cursor-sync-prod -f docker-compose.prod.yml up -d --no-deps --no-build [--force-recreate] api web`.
5. Wait for the old health SHA and bundle.
6. Print `DEPLOY_OUTPUT rollback=ok` and exit `1`, or `rollback=failed` and exit `3` if any step failed.

The rollback works even when `PREV_SHA` predates `scripts/deploy-prod.sh` (such as `c126503`). Checking out `PREV_SHA` removes the running script file, and bash keeps executing from its open file descriptor. The tests cover this case.

### Image names and how the rollback retag takes effect

Unless a service sets `image:`, compose names the image it builds `<project>-<service>` with the tag `latest`. With `-p cursor-sync-prod` that is `cursor-sync-prod-api` and `cursor-sync-prod-web`, which `docker inspect` reports as `Config.Image`.

The script does not hard-code these names. At preflight it reads each running container's `Config.Image` and image ID, and checks that the reference is one of `docker compose config --images`. It then tags that ID as `<repo>:rollback-$PREV_SHA`, where `<repo>` is the reference without its tag.

A build moves the reference (for example `cursor-sync-prod-api:latest`) to the new image. On rollback, `docker tag <repo>:rollback-$PREV_SHA <ref>` points it back at the old image ID. `up -d --no-deps --no-build --force-recreate` then recreates `api` and `web` from that reference without building, and the health gate confirms the old `gitSha` and bundle.

An `image:` reference pinned by digest (`@sha256:`) is refused at preflight, because a digest cannot be re-pointed.

Web bundle rule: Vite names `index-<hash>.js` by content. The served bundle must therefore equal the bundle inside the freshly built `web` image. It may equal the previous bundle only when the build produced identical web output, for example an API-only change or a redeploy. That case is reported as `web_changed=false` instead of failing the deploy.

If the GitHub job is cancelled or the SSH connection drops, the server log keeps the full record (the log writer ignores a closed pipe). Check it before retrying.

Settings (environment variables, all optional):

| Variable | Default |
| --- | --- |
| `DEPLOY_LOG` | unset (then `LOG_DIR`) |
| `DEPLOY_COMPOSE_FILE` | `docker-compose.prod.yml` |
| `BACKUP_DIR` / `BACKUP_KEEP` | `~/backups` / `10` |
| `LOG_DIR` | `~/deploy-logs` |
| `LOCK_FILE` | `~/.cursor-sync-deploy-prod.lock` |
| `MIN_FREE_MB` | `4096` |
| `API_LOCAL_URL` / `WEB_LOCAL_URL` | `http://127.0.0.1:8110` / `http://127.0.0.1:3110` |
| `HEALTH_TIMEOUT_SECONDS` | `180` |
| `ROLLBACK_IMAGE_KEEP` | `3` |

## db/init files

Production has no migrations ledger: `001`-`003` were applied at first boot, `005` is not applied, and `004` is unknown. The deploy therefore never blindly re-runs files. For each tracked `db/init/*.sql` it decides skip or apply from a read-only precheck listed in `scripts/deploy-migrations.map`, then applies only what is missing. The precheck creates no schema.

`scripts/deploy-migrations.map` has one line per object a file creates: `<file> <kind> <object>`, where `kind` is `table` (`schema.table`), `index` (`schema.index`) or `column` (`schema.table.column`). Changes to it need review. The precheck runs in `BEGIN READ ONLY; ... COMMIT;` and uses only catalog lookups:

- `table`: `pg_catalog.pg_tables`
- `index`: `pg_catalog.pg_indexes`
- `column`: `information_schema.columns`

Decision per file, all made in preflight before any change:

| Precheck result | File idempotent | Action |
| --- | --- | --- |
| all objects present | any | skip |
| no objects present | any | apply |
| some objects present | yes | apply (safe to re-run) |
| some objects present | no | refuse: DBA must resolve (exit `1`, only the checkout is restored) |
| no map entry | yes | apply |
| no map entry | no | refuse before touching containers |

Untracked `.sql` files in `db/init` are refused; only `git ls-files` files are considered. After applying a file, its precheck must find every object, otherwise the deploy fails and rolls back (the map is wrong).

A file counts as idempotent when no statement is one of:

- `CREATE TABLE`, `CREATE INDEX`, or `CREATE EXTENSION`/`SCHEMA`/`SEQUENCE` without `IF NOT EXISTS`
- `ADD COLUMN` without `IF NOT EXISTS`
- `CREATE VIEW`/`FUNCTION`/`PROCEDURE`/`TRIGGER`/`RULE` without `OR REPLACE`
- `CREATE TYPE`/`DOMAIN`, `ADD CONSTRAINT`, or `RENAME`
- `DROP` without `IF EXISTS`
- `INSERT` without `ON CONFLICT`

Current files, idempotency verified by running each twice against PostgreSQL 16:

| File | Idempotent | Precheck (all must exist to skip) | Expected on first prod deploy |
| --- | --- | --- | --- |
| `001_schema.sql` | **No** (plain `CREATE TABLE users`, `configs`) | table `public.users`, table `public.configs` | skip |
| `002_login_codes.sql` | **No** (plain `CREATE TABLE login_codes`, `CREATE INDEX login_codes_expires_at_idx`) | table `public.login_codes`, index `public.login_codes_expires_at_idx` | skip |
| `003_email_verification.sql` | Yes | column `public.users.email_verified_at`, table `public.email_verification_tokens`, indexes `public.email_verification_tokens_user_id_idx`, `public.email_verification_tokens_expires_at_idx` | skip |
| `004_e2e_keys.sql` | Yes (its own `BEGIN;`/`COMMIT;` only warn under `--single-transaction`) | tables `public.user_key_material`, `public.key_fetch_audit`, indexes `public.key_fetch_audit_user_fetched_at_idx`, `public.key_fetch_audit_ip_fetched_at_idx`, columns `public.configs.manifest_ciphertext`, `public.configs.manifest_version` | skip if fully present, otherwise apply |
| `005_revoked_session_tokens.sql` | Yes | table `public.revoked_session_tokens`, indexes `public.revoked_session_tokens_user_id_idx`, `public.revoked_session_tokens_expires_at_idx` | apply |

Rules for new files (DBA-owned): additive, idempotent DDL, plus a map entry for every table, index and column the file creates (`tests/deploy` fails if one is missing). No `CREATE INDEX CONCURRENTLY` and nothing else that cannot run inside a transaction. The automatic rollback never reverts the database.

## One-time setup (DevOps)

1. **Wrapper:** install `/home/marcelo/.local/bin/cursor-sync-deploy` with the behaviour and exit codes of the reference above.
2. **Prod checkout** (as `marcelo`):
   - `git -C /home/marcelo/dev/private/cursor-sync-app-prod remote set-url origin https://github.com/Marcelo-Barella/cursor-sync-app.git` (the repo is public, so no credentials are needed on the VPS).
   - `git status --short --untracked-files=no` must print nothing. Tracked files must not be modified, for example by a host-side build that rewrote `apps/web/nginx.conf`.
   - `marcelo` must own the checkout and `.env`, and must be able to run `docker`.
   - The running containers must have been started from this dir with `-p cursor-sync-prod -f docker-compose.prod.yml` (preflight checks names and the working_dir label).
3. **Compose file** (`docker-compose.prod.yml`, untracked):
   - `api`: build arg `GIT_SHA: ${GIT_SHA}`, `ports: ["127.0.0.1:8110:8100"]`.
   - `web`: build arg `VITE_API_URL: https://api.cursor-sync.com`, `ports: ["127.0.0.1:3110:80"]`. Without that arg, the Dockerfile default `http://localhost:8100` is baked into the bundle and the CSP, and the public smoke test fails.
   - `postgres` is untouched.
   - Do not pin `api`/`web` images by digest.
4. **Deploy key:**
   - Generate an ed25519 key pair offline: `ssh-keygen -t ed25519 -N '' -C cursor-sync-deploy@github-actions -f cursor_sync_deploy`.
   - Add the public key to `marcelo`'s `authorized_keys` as `command="/home/marcelo/.local/bin/cursor-sync-deploy",restrict ssh-ed25519 AAAA...`.
5. **Host key:** build the `CONTABO_KNOWN_HOSTS` line on the VPS from its own host key file, not with `ssh-keyscan`. The host part must match `CONTABO_HOST` exactly as the workflow uses it.
   - Port 22: `awk -v h="$HOST" '{ print h, $1, $2 }' /etc/ssh/ssh_host_ed25519_key.pub`
   - Any other port: `awk -v h="[$HOST]:$PORT" '{ print h, $1, $2 }' /etc/ssh/ssh_host_ed25519_key.pub`
6. **GitHub environment `production-contabo`:** Marcelo as required reviewer, deployment branches limited to `main`, and no admin bypass.
7. **Environment secrets** (on `production-contabo`, not repository secrets):

| Secret | Value |
| --- | --- |
| `CONTABO_SSH_KEY` | Private key `cursor_sync_deploy` (OpenSSH format, no passphrase). |
| `CONTABO_HOST` | VPS hostname or IP (must match the known_hosts line). |
| `CONTABO_PORT` | SSH port. |
| `CONTABO_USER` | `marcelo`. |
| `CONTABO_KNOWN_HOSTS` | The line from step 5. |

## Running a deploy

- **Automatic:** merge to `main`, then approve the `production-contabo` environment.
- **Manual or redeploy:** go to **Actions**, then **Deploy production**, then **Run workflow** on branch `main`. It deploys the current `main` head (`github.sha`); there is no SHA input.
- **Redeploying the live SHA is safe:** every precheck finds its objects so all files are skipped, cached images are reused, and the bundle is reported unchanged.

## Manual rollback

**Preferred:** revert the bad change on `main` and let the pipeline deploy the revert. The job summary shows the "Previous checkout SHA", and the backup's `deploy-info` has it too.

**Emergency, on the VPS as `marcelo`** (also the way back to a pre-pipeline release such as `c126503`):

```bash
cd /home/marcelo/dev/private/cursor-sync-app-prod
OLD=<previous full sha>
B=~/backups/<backup dir>
git checkout --detach "$OLD"
install -m 600 "$B/env" .env
docker tag "cursor-sync-prod-api:rollback-$OLD" cursor-sync-prod-api
docker tag "cursor-sync-prod-web:rollback-$OLD" cursor-sync-prod-web
docker compose -p cursor-sync-prod -f docker-compose.prod.yml up -d --no-deps --no-build --force-recreate api web
curl -fsS http://127.0.0.1:8110/health
```

If the compose file sets `image:` for `api`/`web`, use those references instead. To list the rollback tags: `docker image ls --filter 'reference=cursor-sync-prod-*:rollback-*'`.

## Database restore

The deploy never restores the database. Restoring a dump discards every write since the backup, so it is a DBA decision; prefer a forward fix. Each backup is `~/backups/cursor-sync-prod-<UTC ts>-<prev short>/db.dump.gz`, a gzip of a `pg_dump --format=custom` dump.

```bash
cd /home/marcelo/dev/private/cursor-sync-app-prod
B=~/backups/<backup dir>
gzip -dc "$B/db.dump.gz" | docker compose -p cursor-sync-prod -f docker-compose.prod.yml exec -T postgres pg_restore --list | head
docker compose -p cursor-sync-prod -f docker-compose.prod.yml exec -T postgres sh -c 'createdb -U "$POSTGRES_USER" restore_check'
gzip -dc "$B/db.dump.gz" | docker compose -p cursor-sync-prod -f docker-compose.prod.yml exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d restore_check --no-owner --exit-on-error'
```

A full in-place restore needs DBA sign-off and a maintenance window, with the API stopped:

```bash
docker compose -p cursor-sync-prod -f docker-compose.prod.yml stop api
gzip -dc "$B/db.dump.gz" | docker compose -p cursor-sync-prod -f docker-compose.prod.yml exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "${POSTGRES_DB:-$POSTGRES_USER}" --clean --if-exists --no-owner --single-transaction --exit-on-error'
docker compose -p cursor-sync-prod -f docker-compose.prod.yml start api
```

## Web image serving

`apps/web/Dockerfile` builds the SPA with `npm run build -w @cursor-sync/web`. That build runs `scripts/generate-security-headers.mjs`, which renders `apps/web/nginx.conf` from `apps/web/nginx.conf.template` and fills the CSP `connect-src` from the build's `VITE_API_URL`. The runtime stage copies that generated file (`COPY --from=build /app/apps/web/nginx.conf`) to `/etc/nginx/conf.d/default.conf`. nginx listens on port 80 in the container.

The committed `apps/web/nginx.conf` is a stale copy without security headers. It is tracked but listed in `.gitignore`, so any local build rewrites it. The production image at `c126503` was built from that stale copy, so production currently serves no CSP header.

## Local checks

```bash
shellcheck -x scripts/*.sh tests/deploy/stubs/*
actionlint
bats tests/deploy
```

`tests/deploy` builds fixture git repositories: a local bare `origin` whose first release has `db/init` `001`-`004` and no `scripts/`, like `c126503`. Each test simulates the wrapper (fetch, then checkout of the target, then `env PREV_SHA=... DEPLOY_SHA=... DEPLOY_LOG=... bash scripts/deploy-prod.sh <sha>`) and runs the script against PATH shims for `docker` and `curl`, which simulate the `cursor-sync-prod` compose project, the Postgres catalog used by the prechecks, and the health endpoints.
