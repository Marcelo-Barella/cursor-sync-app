# Production deploy (Contabo VPS)

Production runs on the Contabo VPS (`vmi3606088`) from a detached git checkout of this repo in `/home/marcelo/dev/private/cursor-sync-app-prod`, as the user `marcelo`. Images are built on the VPS with `docker compose -f docker-compose.prod.yml build`. The host nginx (not managed here) proxies:

| Public host (behind Cloudflare) | Host nginx upstream | Compose service | Container port |
| --- | --- | --- | --- |
| `https://cursor-sync.com` | `127.0.0.1:3110` | `web` (nginx serving the Vite build) | 80 |
| `https://api.cursor-sync.com` | `127.0.0.1:8110` | `api` (Node) | 8100 |

The compose project is `cursor-sync-prod` (containers `cursor-sync-prod-postgres-1`, `cursor-sync-prod-api-1`, `cursor-sync-prod-web-1`). The same VPS runs unrelated services (pagaeu, Evolution API). The deploy only builds and recreates the `api` and `web` services of this compose project (`--no-deps`). It only reads from `postgres` (`exec pg_dump`, `exec psql`) and never restarts or recreates it. It never runs `down`, `restart`, `rm` or `--remove-orphans`, and it never touches the host nginx or other containers.

## Contract

| Who | What |
| --- | --- |
| GitHub Actions (`.github/workflows/deploy-prod.yml`) | Resolves and validates the target SHA, runs the gates, waits for the `production-contabo` environment, then runs exactly one remote command: `ssh -p $CONTABO_PORT $CONTABO_USER@$CONTABO_HOST "deploy <40-hex sha>"`. Afterwards it runs the public smoke test and writes the job summary. |
| DevOps wrapper (root-owned, on the VPS, **not in this repo**) | SSH forced command for the deploy key. Takes its own `flock`, `cd`s to the prod dir, records `PREV_SHA=$(git rev-parse HEAD)`, runs `git fetch origin main`, verifies the SHA is on `origin/main`, runs `git checkout --detach <sha>`, then `exec env PREV_SHA=$PREV_SHA bash scripts/deploy-prod.sh <sha>`. |
| `scripts/deploy-prod.sh <sha>` (this repo, at the target commit) | Backup, rollback tags, `GIT_SHA` in `.env`, `db/init` files, build, `up`, health gate. On any failure after its contract checks, it rolls back and exits 1. It never fetches or checks out the target itself. |

### Workflow

- **Triggers:** `push` to `main` and `workflow_dispatch`. Every job is skipped unless the run is on `refs/heads/main`.
- **Target:** `github.sha` of the run. A dispatch can instead pass a full SHA in the `sha` input. Either way, `resolve` requires `^[0-9a-f]{40}$`, an existing commit and ancestry of `origin/main`. The `deploy` job checks the 40-hex format again right before it calls `ssh`.
- **Gates (`needs`):**
  - `api-tests`: the reusable `api-tests.yml` at the target SHA.
  - `web-build`: `npm run build -w @cursor-sync/web` (`tsc -b && vite build`) with `VITE_API_URL=https://api.cursor-sync.com`.
- **Deploy job settings:**
  - `environment: production-contabo`, `concurrency: deploy-prod` (never cancelled), `permissions: contents: read`, and `timeout-minutes` on every job.
  - All actions are pinned to commit SHAs.
- **SSH:**
  - The key and known_hosts secrets are written to mode-600 files under `$RUNNER_TEMP` and deleted at the end of the job.
  - Options: `StrictHostKeyChecking=yes`, `UserKnownHostsFile` set to that file, `GlobalKnownHostsFile=/dev/null`, `BatchMode=yes`, `IdentitiesOnly=yes`, no forwarding, no TTY, and stdin from `/dev/null`.
  - The workflow never runs `ssh-keyscan`, never uses `scp`, and sends no other command.
- **Result:**
  - The workflow prints the server output.
  - It reads `DEPLOY_OUTPUT key=value` lines, runs the public smoke test, and writes the job summary.
  - The public smoke test goes through Cloudflare. It checks that `/health` reports the new short SHA, that the site serves the newly built `index-*.js`, and that the response has the CSP header and CSP meta tag.

### Reference wrapper (reference, DevOps owns the real one)

This only shows the behaviour `deploy-prod.sh` relies on. It is not installed from this repo.

<!-- reference-wrapper:begin -->
```bash
#!/usr/bin/env bash
set -euo pipefail
readonly PROD_DIR=/home/marcelo/dev/private/cursor-sync-app-prod
readonly LOCK_FILE=/home/marcelo/.cursor-sync-deploy-wrapper.lock

request=${SSH_ORIGINAL_COMMAND:-}
if [[ ! $request =~ ^deploy\ ([0-9a-f]{40})$ ]]; then
  echo "rejected: expected 'deploy <40-hex sha>'" >&2
  exit 2
fi
sha=${BASH_REMATCH[1]}

exec 9>>"$LOCK_FILE"
flock -n 9 || { echo "another deploy is running" >&2; exit 75; }

cd "$PROD_DIR"
PREV_SHA=$(git rev-parse HEAD)
git fetch --quiet origin main
git merge-base --is-ancestor "$sha" origin/main || { echo "rejected: $sha is not on origin/main" >&2; exit 2; }
git cat-file -e "$sha:scripts/deploy-prod.sh" || { echo "rejected: $sha has no scripts/deploy-prod.sh" >&2; exit 2; }
git checkout --quiet --detach "$sha"
exec env PREV_SHA="$PREV_SHA" bash scripts/deploy-prod.sh "$sha"
```
<!-- reference-wrapper:end -->

The `scripts/deploy-prod.sh` existence check is recommended. Without it, a SHA that predates this pipeline (for example the current production commit `c126503`) would be checked out and then `exec` would fail, leaving the checkout moved with no rollback.

## What `scripts/deploy-prod.sh <sha>` does

It assumes:

- cwd is the prod dir.
- `HEAD` is `<sha>`.
- `PREV_SHA` is the previous `HEAD`.
- The untracked `docker-compose.prod.yml` and `.env` are present.

| Step | Detail | On failure |
| --- | --- | --- |
| Contract checks | `<sha>` is 40-hex. `PREV_SHA` is 40-hex and a commit in the checkout. `HEAD == <sha>`. `docker-compose.prod.yml` and `.env` exist. It takes its own non-blocking `flock` on `~/.cursor-sync-deploy-prod.lock`, a different file from the wrapper's lock. | Exit 1. Nothing is changed and no rollback runs, because the inputs cannot be trusted. |
| Logging | Every line is timestamped (UTC) and written to `~/deploy-logs/<ts>-deploy-<pid>.log` and to the SSH session. No `set -x`, and `.env` is never printed. | n/a |
| Preflight | Checks:<br>- required commands and `docker compose`<br>- free space (`MIN_FREE_MB`) on the prod dir, `~/backups` and the Docker root<br>- no local modifications to tracked files<br>- exactly one running `postgres`, `api` and `web` container in this project<br>- `api:8100` and `web:80` published on `127.0.0.1:8110` and `:3110`<br>- current `/health` is `ok` (records the old `gitSha`)<br>- current served bundle<br>- every `db/init/*.sql` passes the re-runnability guard (see [db/init files](#dbinit-files)) | Rollback (checkout of `PREV_SHA`), exit 1. |
| Backup | `mkdir -p ~/backups`. `pg_dump --format=custom --compress=0` via `docker compose exec -T postgres`, gzip, verified with `gzip -t` and `pg_restore --list`. Copies of `.env`, `docker-compose.prod.yml` and a `deploy-info` file go into `~/backups/cursor-sync-prod-<UTC ts>-<prev short>/` (mode 700). Only the newest `BACKUP_KEEP` directories matching that name pattern are pruned; other files in `~/backups` are never touched. | Rollback, exit 1. |
| Rollback tags | `docker tag <running image id> <repo>:rollback-$PREV_SHA` for `api` and `web`. | Rollback, exit 1. |
| `.env` | Sets `GIT_SHA=<short sha>` atomically (temp file in the same directory, same mode, `mv`). | `.env` restored from the backup copy. |
| db/init | Every `db/init/*.sql` in byte order, each one through `psql -X -q -v ON_ERROR_STOP=1 --single-transaction`, preceded by `SET lock_timeout = '15s'`. | Rollback, exit 1. A failing file leaves no partial objects (single transaction). Files that already succeeded are not reverted. |
| Build | `docker compose -f docker-compose.prod.yml build api web`. Reads the bundle name from the built image (`docker run --rm --network none --entrypoint cat ... index.html`). | Rollback tags re-applied, then `up -d --no-deps --no-build api web`, exit 1. |
| Up | `docker compose -f docker-compose.prod.yml up -d --no-deps --no-build api web`. | Rollback with `--force-recreate`, exit 1. |
| Health gate | Polls `127.0.0.1:8110/health` until `status=ok` and `gitSha=<short sha>`, and `127.0.0.1:3110/` until it serves the bundle from the new image, both within `HEALTH_TIMEOUT_SECONDS`. Then checks that both containers run the freshly built image IDs. | Rollback, then waits for the old `gitSha` and old bundle, exit 1. |
| Prune | Keeps the newest `ROLLBACK_IMAGE_KEEP` `rollback-*` tags per image (never the one just created) and runs `docker image prune --force --filter label=com.docker.compose.project=cursor-sync-prod`, which only removes dangling images of this project. A failure here is logged and does not fail the deploy. | n/a |

The rollback, in this order:

1. `git checkout --detach $PREV_SHA`.
2. Restore `.env` from the backup.
3. Re-apply the rollback tags (`docker tag <repo>:rollback-$PREV_SHA <ref>`).
4. `docker compose up -d --no-deps --no-build [--force-recreate] api web`.
5. Wait for the old health SHA and bundle.
6. Print `DEPLOY_OUTPUT rollback=ok` (or `rollback=failed` if any step failed) and exit 1.

The rollback works even when `PREV_SHA` predates `scripts/deploy-prod.sh` (such as `c126503`). Checking out `PREV_SHA` removes the running script file, and bash keeps executing from its open file descriptor. The tests cover this case.

### Image names and how the rollback retag takes effect

Unless a service sets `image:`, compose names the image it builds `<project>-<service>` with the tag `latest`. Here that is `cursor-sync-prod-api` and `cursor-sync-prod-web`, which `docker inspect` reports as `Config.Image`.

The script does not hard-code these names. At preflight it reads each running container's `Config.Image` (the reference compose uses) and its image ID. It then tags that ID as `<repo>:rollback-$PREV_SHA`, where `<repo>` is the reference without its tag.

A build moves the reference (for example `cursor-sync-prod-api:latest`) to the new image. On rollback, `docker tag <repo>:rollback-$PREV_SHA <ref>` points it back at the old image ID. `up -d --no-deps --no-build --force-recreate` then recreates `api` and `web` from that reference without building, and the health gate confirms the old `gitSha` and bundle.

An `image:` reference pinned by digest (`@sha256:`) is refused at preflight, because a digest cannot be re-pointed.

Web bundle rule: Vite names `index-<hash>.js` by content. The served bundle must therefore equal the bundle inside the freshly built `web` image. It may equal the previous bundle only when the build produced identical web output, for example an API-only change or a redeploy. That case is reported as `web_changed=false` instead of failing the deploy.

`deploy-prod.sh` itself always exits `0` (deployed) or `1` (refused, failed, or failed and rolled back). The `DEPLOY_OUTPUT rollback=ok|failed` line says whether a rollback ran and whether it worked. The wrapper's own rejections use its own codes; the reference uses `2` (rejected) and `75` (locked).

If the GitHub job is cancelled or the SSH connection drops, the server log keeps the full record (the log writer ignores a closed pipe). Check it before retrying.

Settings (environment variables, all optional):

| Variable | Default |
| --- | --- |
| `DEPLOY_COMPOSE_FILE` | `docker-compose.prod.yml` |
| `BACKUP_DIR` / `BACKUP_KEEP` | `~/backups` / `10` |
| `LOG_DIR` | `~/deploy-logs` |
| `LOCK_FILE` | `~/.cursor-sync-deploy-prod.lock` |
| `MIN_FREE_MB` | `4096` |
| `API_LOCAL_URL` / `WEB_LOCAL_URL` | `http://127.0.0.1:8110` / `http://127.0.0.1:3110` |
| `HEALTH_TIMEOUT_SECONDS` | `180` |
| `ROLLBACK_IMAGE_KEEP` | `3` |

## db/init files

Every deploy runs every `db/init/*.sql`, so every file must be safely re-runnable. There is no migrations ledger.

Before anything changes, preflight lints each file and refuses the deploy (then checks out `PREV_SHA` again) if any statement is one of:

- `CREATE TABLE`, `CREATE INDEX`, or `CREATE EXTENSION`/`SCHEMA`/`SEQUENCE` without `IF NOT EXISTS`
- `ADD COLUMN` without `IF NOT EXISTS`
- `CREATE VIEW`/`FUNCTION`/`PROCEDURE`/`TRIGGER`/`RULE` without `OR REPLACE`
- `CREATE TYPE`/`DOMAIN`, `ADD CONSTRAINT`, or `RENAME`
- `DROP` without `IF EXISTS`
- `INSERT` without `ON CONFLICT`

Current status, verified by running all files twice against PostgreSQL 16:

| File | Re-runnable | Notes |
| --- | --- | --- |
| `001_schema.sql` | **No** | Plain `CREATE TABLE users` and `CREATE TABLE configs`. Re-run fails with `relation "users" already exists`. |
| `002_login_codes.sql` | **No** | Plain `CREATE TABLE login_codes` and `CREATE INDEX login_codes_expires_at_idx`. |
| `003_email_verification.sql` | Yes | |
| `004_e2e_keys.sql` | Yes | Uses `IF NOT EXISTS` throughout. It has its own `BEGIN;`/`COMMIT;`, which under `--single-transaction` only produces warnings. |
| `005_revoked_session_tokens.sql` | Yes | Not yet applied on production. The first deploy creates it. |

**Blocker:** until DBA makes `001` and `002` re-runnable, every deploy stops at preflight with `not re-runnable: 001_schema.sql: ...` and changes nothing.

Rules for new files (DBA-owned): additive, re-runnable DDL only, following the rules above. No `CREATE INDEX CONCURRENTLY` and nothing else that cannot run inside a transaction. The automatic rollback never reverts the database.

## One-time setup (DevOps)

1. **Wrapper:** install the root-owned wrapper (see the reference above).
2. **Prod checkout** (as `marcelo`):
   - `git -C /home/marcelo/dev/private/cursor-sync-app-prod remote set-url origin https://github.com/Marcelo-Barella/cursor-sync-app.git` (the repo is public, so no credentials are needed on the VPS).
   - `git status --short --untracked-files=no` must print nothing. Tracked files must not be modified, for example by a host-side build that rewrote `apps/web/nginx.conf`.
   - `marcelo` must own the checkout and `.env`, and must be able to run `docker`.
3. **Compose file** (`docker-compose.prod.yml`, untracked):
   - `api`: build arg `GIT_SHA: ${GIT_SHA}`, `ports: ["127.0.0.1:8110:8100"]`.
   - `web`: build arg `VITE_API_URL: https://api.cursor-sync.com`, `ports: ["127.0.0.1:3110:80"]`. Without that arg, the Dockerfile default `http://localhost:8100` is baked into the bundle and the CSP, and the public smoke test fails.
   - `postgres` is untouched.
   - Do not pin `api`/`web` images by digest.
4. **Deploy key:**
   - Generate an ed25519 key pair offline: `ssh-keygen -t ed25519 -N '' -C cursor-sync-deploy@github-actions -f cursor_sync_deploy`.
   - Add the public key to `marcelo`'s `authorized_keys` as `command="<wrapper path>",restrict ssh-ed25519 AAAA...`.
5. **Host key:** build the `CONTABO_KNOWN_HOSTS` line on the VPS from its own host key file, not with `ssh-keyscan`. The host part must match `CONTABO_HOST` exactly as the workflow uses it.
   - Port 22: `awk -v h="$HOST" '{ print h, $1, $2 }' /etc/ssh/ssh_host_ed25519_key.pub`
   - Any other port: `awk -v h="[$HOST]:$PORT" '{ print h, $1, $2 }' /etc/ssh/ssh_host_ed25519_key.pub`
6. **GitHub environment `production-contabo`:** required reviewers, prevent self-review, deployment branches limited to `main`, and no admin bypass.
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
- **Manual or redeploy:** go to **Actions**, then **Deploy production**, then **Run workflow** on branch `main`. Leave `sha` empty for the run's commit, or enter a full 40-hex SHA on `main`.
- **Redeploying the live SHA is safe:** all files are re-runnable, cached images are reused, and the bundle is reported unchanged.

## Manual rollback

**Preferred:** run **Deploy production** with `sha` set to the previous SHA. The job summary shows it as "Previous checkout SHA", and the backup's `deploy-info` has it too. This only works for commits that contain `scripts/deploy-prod.sh`.

**Emergency, on the VPS as `marcelo`** (also the way back to a pre-pipeline release such as `c126503`):

```bash
cd /home/marcelo/dev/private/cursor-sync-app-prod
OLD=<previous full sha>
B=~/backups/<backup dir>
git checkout --detach "$OLD"
install -m 600 "$B/env" .env
docker tag "cursor-sync-prod-api:rollback-$OLD" cursor-sync-prod-api
docker tag "cursor-sync-prod-web:rollback-$OLD" cursor-sync-prod-web
docker compose -f docker-compose.prod.yml up -d --no-deps --no-build --force-recreate api web
curl -fsS http://127.0.0.1:8110/health
```

If the compose file sets `image:` for `api`/`web`, use those references instead. To list the rollback tags: `docker image ls --filter 'reference=cursor-sync-prod-*:rollback-*'`.

## Database restore

The deploy never restores the database. Restoring a dump discards every write since the backup, so it is a DBA decision; prefer a forward fix. Each backup is `~/backups/cursor-sync-prod-<UTC ts>-<prev short>/db.dump.gz`, a gzip of a `pg_dump --format=custom` dump.

```bash
cd /home/marcelo/dev/private/cursor-sync-app-prod
B=~/backups/<backup dir>
gzip -dc "$B/db.dump.gz" | docker compose -f docker-compose.prod.yml exec -T postgres pg_restore --list | head
docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'createdb -U "$POSTGRES_USER" restore_check'
gzip -dc "$B/db.dump.gz" | docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d restore_check --no-owner --exit-on-error'
```

A full in-place restore needs DBA sign-off and a maintenance window, with the API stopped:

```bash
docker compose -f docker-compose.prod.yml stop api
gzip -dc "$B/db.dump.gz" | docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "${POSTGRES_DB:-$POSTGRES_USER}" --clean --if-exists --no-owner --single-transaction --exit-on-error'
docker compose -f docker-compose.prod.yml start api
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

`tests/deploy` builds fixture git repositories: a local bare `origin` whose first release has no `scripts/`, like `c126503`. Each test simulates the wrapper (fetch, then checkout of the target, then `PREV_SHA=... bash scripts/deploy-prod.sh <sha>`) and runs the script against PATH shims for `docker` and `curl`, which simulate the compose project, Postgres and the health endpoints.
