# Production deploy (Contabo VPS)

Production runs on the Contabo VPS (`vmi3606088`, Debian) from a detached git checkout of this repo. Images are built on the VPS with `docker compose -f docker-compose.prod.yml build` and the host nginx (not managed here) proxies:

| Public host (behind Cloudflare) | Host nginx upstream | Compose service | Container port |
| --- | --- | --- | --- |
| `https://cursor-sync.com` | `127.0.0.1:3110` | `web` (nginx serving the Vite build) | 80 |
| `https://api.cursor-sync.com` | `127.0.0.1:8110` | `api` (Node) | 8100 |

The same VPS runs unrelated services (pagaeu, Evolution API). The deploy tooling only ever builds and recreates the `api` and `web` services of the cursor-sync compose project and only reads from `postgres` (`pg_dump`, `psql`). It never runs `down`, `restart`, `rm`, `--remove-orphans`, or anything against other containers, and it never touches the host nginx.

## Pieces

| File | Runs on | Purpose |
| --- | --- | --- |
| `.github/workflows/deploy-prod.yml` | GitHub Actions | Resolves the target SHA, runs the gates, waits for the `production` environment approval, calls the VPS over SSH, then runs the public smoke test and writes the job summary. |
| `.github/workflows/api-tests.yml` | GitHub Actions | API tests; also a reusable workflow (`workflow_call`) used as a deploy gate. |
| `.github/workflows/deploy-scripts.yml` | GitHub Actions | ShellCheck, actionlint and the bats tests in `tests/deploy`; also a deploy gate (run on the workflow's own commit, because that tooling is what deploys). |
| `scripts/deploy-wrapper.sh` | VPS, installed as `/opt/cursor-sync/bin/deploy-wrapper` | SSH forced command. Accepts only a 40-hex SHA reachable from `origin/main` and runs the deploy script. |
| `scripts/deploy-prod.sh` | VPS (fetched from `origin/main` by the wrapper on every deploy) | The deploy itself: preflight, backup, checkout, build, migrations, health gate, automatic rollback. |
| `scripts/deploy-public-check.sh` | GitHub Actions | Public snapshot before deploy and smoke test after deploy through Cloudflare. |
| `db/deploy/000_schema_migrations_ledger.sql` | VPS (via `psql`) | DDL for the `schema_migrations` ledger (DBA review required). |

### Deploy flow

1. `push` to `main` (docs-only changes are ignored) or `workflow_dispatch` from `main`.
2. `resolve` turns the input into a full SHA and checks that it is reachable from `origin/main`.
3. Gates run in parallel: API tests (Postgres service + `db/init`), web type-check and production build (`tsc -b && vite build` with `VITE_API_URL=https://api.cursor-sync.com`), and the deploy-script checks.
4. The `deploy` job waits for a required reviewer on the `production` environment. Only one deploy job runs at a time (`concurrency: deploy-prod`, never cancelled). If several runs queue up, GitHub keeps only the newest pending one.
5. The runner records the public `gitSha` and bundle, then runs `ssh cursor-sync-prod <sha>`. The SHA is the only thing sent.
6. On the VPS, `sshd` ignores the requested command and runs the wrapper. The wrapper reads the SHA from `SSH_ORIGINAL_COMMAND`, validates it (`^[0-9a-f]{40}$`), takes the deploy lock, runs `git fetch --prune origin`, checks that the commit exists and is an ancestor of `origin/main`, copies `scripts/deploy-prod.sh` from `origin/main` to a private temp file, and runs `deploy-prod.sh deploy <sha>`.
7. `deploy-prod.sh` (details below) either succeeds or rolls back and exits non-zero.
8. The runner verifies through Cloudflare that `https://api.cursor-sync.com/health` reports the new short SHA and that `https://cursor-sync.com` serves the newly built `index-*.js` with a CSP header (allowing `https://api.cursor-sync.com` in `connect-src`) and the CSP meta tag. The job summary lists the old and new SHA, bundle names, backup path, migration count and rollback status.

### What `deploy-prod.sh deploy <sha>` does

| Step | Detail | Undo on failure |
| --- | --- | --- |
| Lock | `flock -n` on `$LOCK_FILE`; a second deploy exits 75 immediately. | n/a |
| Logging | Every line is timestamped (UTC) and written to `$LOG_DIR/<ts>-deploy-<pid>.log` and to the SSH session. | n/a |
| Preflight | Required commands, `docker compose`, free space (`MIN_FREE_MB`) on the prod dir, backup dir and Docker root. No local modifications to tracked files. `git fetch --prune origin` and the ancestor check. Exactly one running `postgres`, `api` and `web` container in this compose project. `api:8100` and `web:80` published on the ports of `API_LOCAL_URL` and `WEB_LOCAL_URL`. Current `/health` is `ok` (records the old `gitSha`). Current served bundle. Ledger is baselined and its checksums match the target commit. | Nothing has changed yet. |
| Backup | `pg_dump --format=custom --compress=0` through `docker compose exec -T postgres`, gzip, verified with `gzip -t` and `pg_restore --list`, plus copies of `.env`, `docker-compose.prod.yml` and a `deploy-info` file, in `$BACKUP_DIR/<UTC ts>-<old short sha>/` (mode 700). Only the newest `BACKUP_KEEP` backups are kept. | Additive. |
| Rollback images | Tags the images of the running `api` and `web` containers as `<image>:rollback-<old short sha>`. | Additive. |
| Checkout | `git checkout --detach <sha>`. | `git checkout --detach --force <old sha>` |
| `.env` | Sets `GIT_SHA=<short sha>` atomically (temp file in the same directory, same mode, `mv`). | `.env` restored from the backup copy. |
| Build | `docker compose -f docker-compose.prod.yml build api web`. Reads the new bundle name and checks for the CSP meta tag in the built image (`docker run --rm --network none ... cat index.html`). | Image tags reset to `rollback-<old>`. |
| Migrations | See [Migrations](#migrations). Runs after the build so that a build failure never touches the database. | Not reverted (additive). See [Database restore](#database-restore). |
| Up | `docker compose -f docker-compose.prod.yml up -d --no-deps --no-build api web`. | `up -d --no-deps --no-build --force-recreate api web` on the rollback images. |
| Health gate | Polls `API_LOCAL_URL/health` until `status=ok` and `gitSha=<short sha>`, and `WEB_LOCAL_URL/` until it serves the bundle from the new image with a CSP header and CSP meta tag, both within `HEALTH_TIMEOUT_SECONDS`. Then checks that both containers run the freshly built image IDs. | Rollback, then waits for the old `gitSha` and old bundle. |
| Prune | Keeps the newest `ROLLBACK_IMAGE_KEEP` `rollback-*` tags per cursor-sync image and runs `docker image prune --force --filter label=com.docker.compose.project=<project>`, which only removes dangling images that carry this project's compose label. Failures are logged and do not fail the deploy. | n/a |

Web bundle rule: Vite names `index-<hash>.js` by content, so the served bundle must equal the bundle inside the newly built `web` image. It may equal the previous bundle only when the build produced identical web output (for example an API-only change). In that case `web_changed=false` is reported and the public smoke test accepts the unchanged name. Otherwise the new name must be served and must differ from the old one.

Exit codes (wrapper and script): `0` deployed, `1` failed (rolled back, or nothing had changed yet), `2` request rejected or bad usage, `3` failed and the automatic rollback also failed (manual intervention), `75` another deploy holds the lock.

If the GitHub job is cancelled or the SSH connection drops, the server-side deploy keeps running to completion or rollback (the wrapper ignores SIGHUP and the log writer ignores a closed pipe). Check the server log before retrying. The lock prevents overlap.

## One-time VPS setup (DevOps)

All commands run as root on the VPS unless stated otherwise. Replace `/srv/cursor-sync` with the real production checkout directory that contains `docker-compose.prod.yml` and `.env`.

### 1. Users and privileges

Pick one model.

**Option A: deploy user in the `docker` group (simpler).** Membership in `docker` is root-equivalent on the host. The boundary for the CI key is the forced command in `authorized_keys`, which only accepts a SHA on `main`.

```bash
adduser --disabled-password --gecos "cursor-sync deploy" --shell /bin/bash cursor-deploy
usermod -aG docker cursor-deploy
```

**Option B: SSH user without docker, narrowly scoped sudo (least privilege).** The SSH login user can only run the wrapper as a separate docker-capable user.

```bash
adduser --disabled-password --gecos "cursor-sync deploy (ssh)" --shell /bin/bash cursor-deploy
adduser --disabled-password --gecos "cursor-sync ops" --shell /bin/bash cursor-ops
usermod -aG docker cursor-ops
cat >/etc/sudoers.d/cursor-sync-deploy <<'EOF'
Defaults:cursor-deploy env_reset, env_keep += "SSH_ORIGINAL_COMMAND SSH_CONNECTION"
cursor-deploy ALL=(cursor-ops) NOPASSWD: /opt/cursor-sync/bin/deploy-wrapper
EOF
chmod 0440 /etc/sudoers.d/cursor-sync-deploy
visudo -cf /etc/sudoers.d/cursor-sync-deploy
```

The login shell must be a real shell (`/bin/bash`), because `sshd` runs forced commands through it. Neither user gets a password or any other sudo rule. Below, `DEPLOY_RUN_AS` is `cursor-deploy` (option A) or `cursor-ops` (option B).

### 2. Directories, ownership and config

```bash
install -d -o root -g root -m 0755 /opt/cursor-sync /opt/cursor-sync/bin /opt/cursor-sync/etc
install -d -o DEPLOY_RUN_AS -g DEPLOY_RUN_AS -m 0750 /opt/cursor-sync/logs /opt/cursor-sync/run
install -d -o DEPLOY_RUN_AS -g DEPLOY_RUN_AS -m 0700 /opt/cursor-sync/backups
chown -R DEPLOY_RUN_AS:DEPLOY_RUN_AS /srv/cursor-sync
chmod 600 /srv/cursor-sync/.env
```

`DEPLOY_RUN_AS` must own the checkout (it runs `git fetch`/`checkout`) and `.env` (it rewrites `GIT_SHA`). If ownership has to stay with another user, add `git config --system --add safe.directory /srv/cursor-sync` and grant write access to the checkout and `.env` instead.

Create `/opt/cursor-sync/etc/deploy.conf` (root-owned, `0644`, or `0640` with group `DEPLOY_RUN_AS`). The format is plain `KEY=value` with no quotes and no shell expansion. Unknown keys are rejected.

```ini
PROD_DIR=/srv/cursor-sync
DEPLOY_COMPOSE_FILE=docker-compose.prod.yml
DEPLOY_ROOT=/opt/cursor-sync
BACKUP_DIR=/opt/cursor-sync/backups
BACKUP_KEEP=10
LOG_DIR=/opt/cursor-sync/logs
LOCK_FILE=/opt/cursor-sync/run/deploy.lock
MIN_FREE_MB=4096
API_LOCAL_URL=http://127.0.0.1:8110
WEB_LOCAL_URL=http://127.0.0.1:3110
HEALTH_TIMEOUT_SECONDS=180
ROLLBACK_IMAGE_KEEP=3
```

Only `PROD_DIR` is required; the other values above are the defaults. Settings already present in the environment win over the file. `sshd` must not accept these variable names from clients: keep `PermitUserEnvironment no` (the default) and do not extend `AcceptEnv` beyond the Debian default `LANG LC_*`.

### 3. Git remote

The production checkout was never fetched. As `DEPLOY_RUN_AS`:

```bash
git -C /srv/cursor-sync remote -v
git -C /srv/cursor-sync remote set-url origin https://github.com/Marcelo-Barella/cursor-sync-app.git
git -C /srv/cursor-sync fetch --prune origin
git -C /srv/cursor-sync status --short --untracked-files=no
```

The repository is public, so no credentials are stored on the VPS. `status` must print nothing: the deploy refuses to run while tracked files have local modifications (for example a host-side `npm run build` that rewrote `apps/web/nginx.conf`). `docker-compose.prod.yml` and `.env` are untracked and are left alone by checkouts.

### 4. Compose file expectations

`docker-compose.prod.yml` stays in the prod dir (it is not in the repo). The deploy checks the port mappings at preflight. Confirm it has:

- `api`: `build:` with `args: GIT_SHA: ${GIT_SHA}` and `ports: ["127.0.0.1:8110:8100"]`.
- `web`: `build:` with `args: VITE_API_URL: https://api.cursor-sync.com` and `ports: ["127.0.0.1:3110:80"]`. Without that build arg, the Dockerfile default `http://localhost:8100` is baked into the bundle and the CSP, and the public smoke test fails.
- `postgres` keeps its named volume. The deploy only runs `exec` against it.

### 5. Install the wrapper

From a reviewed `origin/main` (after this pipeline has merged to `main`):

```bash
git -C /srv/cursor-sync show origin/main:scripts/deploy-wrapper.sh >/tmp/deploy-wrapper
install -o root -g root -m 0755 /tmp/deploy-wrapper /opt/cursor-sync/bin/deploy-wrapper
rm /tmp/deploy-wrapper
```

The wrapper is root-owned so the deploy user cannot change it. Reinstall it the same way whenever `scripts/deploy-wrapper.sh` changes on `main`. `deploy-prod.sh` itself needs no installation: the wrapper always runs the copy from `origin/main`.

### 6. Deploy key with a forced command

Generate the key pair on a trusted workstation, never on the VPS or a runner:

```bash
ssh-keygen -t ed25519 -N '' -C 'cursor-sync-deploy@github-actions' -f cursor_sync_deploy
```

Install the public key for the SSH user with a forced command. Keep `authorized_keys` root-owned so a compromised deploy session cannot add keys:

```bash
install -d -o root -g cursor-deploy -m 0750 /home/cursor-deploy/.ssh
# Option A
printf 'command="/opt/cursor-sync/bin/deploy-wrapper",restrict %s\n' "$(cat cursor_sync_deploy.pub)" >/home/cursor-deploy/.ssh/authorized_keys
# Option B
printf 'command="sudo -n -u cursor-ops /opt/cursor-sync/bin/deploy-wrapper",restrict %s\n' "$(cat cursor_sync_deploy.pub)" >/home/cursor-deploy/.ssh/authorized_keys
chown root:cursor-deploy /home/cursor-deploy/.ssh/authorized_keys
chmod 0640 /home/cursor-deploy/.ssh/authorized_keys
```

`restrict` disables port, agent and X11 forwarding, PTY allocation and `~/.ssh/rc`. GitHub-hosted runner IPs are not stable, so a `from=` restriction is not practical unless you use self-hosted or larger runners with static IPs.

### 7. Pinned host key for the runner

The workflow connects with `HostKeyAlias cursor-sync-prod` and `StrictHostKeyChecking yes` and never runs `ssh-keyscan`. Build the known_hosts line from the server's own host key file (do not scan it over the network):

```bash
awk '{ print "cursor-sync-prod", $1, $2 }' /etc/ssh/ssh_host_ed25519_key.pub
```

The output (one line: `cursor-sync-prod ssh-ed25519 AAAA...`) is the `DEPLOY_KNOWN_HOSTS` secret. Because of the alias, the line does not depend on the hostname, IP or port you use for `DEPLOY_HOST`/`DEPLOY_PORT`. Rotate the secret if the host key ever changes.

### 8. GitHub environment and secrets

In the repository settings, under **Environments**, create `production`:

- **Required reviewers**: the DevOps approvers. Enable **Prevent self-review**.
- **Deployment branches and tags**: **Selected branches**, `main` only.
- Do not allow administrators to bypass the protection rules.

Add these as **environment secrets** of `production` (not repository secrets):

| Secret | Value |
| --- | --- |
| `DEPLOY_SSH_KEY` | Contents of `cursor_sync_deploy` (private key, OpenSSH format, no passphrase). |
| `DEPLOY_HOST` | VPS hostname or IP. |
| `DEPLOY_PORT` | SSH port (for example `22`). |
| `DEPLOY_USER` | `cursor-deploy`. |
| `DEPLOY_KNOWN_HOSTS` | The line from step 7. |

Delete the local private key after storing it. The workflow writes the key, known_hosts and an SSH config file under `$RUNNER_TEMP` with mode 600, passes nothing secret on any command line, and deletes the files at the end of the job.

### 9. Verify the forced command

From the trusted workstation (with the private key still available) or after storing it, check that the wrapper refuses anything but a main SHA:

```bash
ssh -i cursor_sync_deploy cursor-deploy@HOST            # rejected: request is not a 40-character lowercase hex commit SHA (exit 2)
ssh -i cursor_sync_deploy cursor-deploy@HOST 'id'       # rejected (exit 2)
```

Each attempt is logged with `logger -t cursor-sync-deploy` (`journalctl -t cursor-sync-deploy`).

## First run: baseline the migrations ledger

`db/init/*.sql` only runs on the first boot of an empty Postgres volume. Production already has `001`-`004` and is missing `005_revoked_session_tokens.sql`. `001_schema.sql` and `002_login_codes.sql` use plain `CREATE TABLE`/`CREATE INDEX` and cannot be re-run, so the existing files must be recorded in the ledger without executing them. This is a one-time manual step. Until it is done, every deploy stops at preflight with `run the one-time baseline`.

Prerequisites: DBA has approved `db/deploy/000_schema_migrations_ledger.sql`, this pipeline is on `main`, and steps 1-5 above are done. As `DEPLOY_RUN_AS` on the VPS:

```bash
cd /srv/cursor-sync
git fetch --prune origin
git show origin/main:scripts/deploy-prod.sh >/opt/cursor-sync/run/deploy-prod-baseline.sh
bash /opt/cursor-sync/run/deploy-prod-baseline.sh baseline 004_e2e_keys.sql
rm /opt/cursor-sync/run/deploy-prod-baseline.sh
```

`baseline <file>`:

1. Creates `public.schema_migrations` if it does not exist (DDL from `origin/main:db/deploy/000_schema_migrations_ledger.sql`).
2. For every `origin/main:db/init/*.sql` up to and including `<file>`, parses the extensions, tables, indexes and added columns the file creates and checks that each one exists in the database. It refuses to record a file if anything is missing. For example, `baseline 005_revoked_session_tokens.sql` is refused on production because `revoked_session_tokens` does not exist.
3. Records the verified files with their sha256 and `baseline = true` in one transaction. It executes none of their SQL.

It is idempotent: running it again records nothing. Verify the result:

```bash
docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'psql -U "$POSTGRES_USER" -d "${POSTGRES_DB:-$POSTGRES_USER}" -c "TABLE schema_migrations"'
```

The first pipeline deploy then applies `005_revoked_session_tokens.sql` and records it with `baseline = false`.

## Migrations

On every deploy, after the build:

1. Applies the ledger DDL (`CREATE TABLE IF NOT EXISTS`).
2. Lists `db/init/*.sql` of the target commit in byte order. Names must match `NNN_name.sql`.
3. For a file already in the ledger, checks that the sha256 is unchanged. If an applied file changed, the deploy stops. This is also checked at preflight against the target commit, before anything changes.
4. Each new file runs through `psql -X -v ON_ERROR_STOP=1 --single-transaction`, preceded by `SET LOCAL lock_timeout = '15s'` and followed by the ledger `INSERT` in the same transaction. A failing file leaves no partial objects and no ledger row, and the deploy rolls back the app.

Rules for new migration files (DBA-owned):

- Add a new numbered file. Never edit a file that has been applied anywhere, or the checksum guard blocks deploys.
- Do not use `BEGIN`/`COMMIT`/`ROLLBACK` inside the file. With `--single-transaction`, an inner `COMMIT` ends the wrapping transaction early, so the ledger row is no longer atomic with the file. (`004_e2e_keys.sql` does this, but it is idempotent and is baselined on production.)
- No `CREATE INDEX CONCURRENTLY` or other statements that cannot run inside a transaction.
- Prefer additive, re-runnable DDL (`IF NOT EXISTS`). Destructive changes need an explicit plan, because the automatic rollback never reverts the database.

## Running a deploy

- **Automatic**: merge to `main`. The workflow runs the gates and then waits for approval on the `production` environment.
- **Manual / redeploy / roll forward**: **Actions**, then **Deploy production**, then **Run workflow**, with branch `main`. Leave `ref` empty to deploy the commit the workflow runs on, or enter a full SHA (or a ref) that is on `main`. Runs from other branches skip every job.
- Redeploying the SHA that is already live is safe: no migrations apply, cached images are reused, containers are not recreated, and the web bundle is reported unchanged.

## Manual rollback

**Preferred: redeploy the previous SHA.** Run **Deploy production** with `ref` set to the previous SHA (the job summary shows it as "Previous checkout SHA"; the backup's `deploy-info` has it too). This goes through the same gates, health checks and automatic rollback. Already-applied migrations stay, since they are additive. The deploy tooling always comes from the current `main` (the wrapper runs `origin/main:scripts/deploy-prod.sh`, and the deploy-script gate and public check use the workflow's own commit), so the target only has to pass the API tests and the web build. Its web build must also contain the CSP meta tag and nginx CSP header, which every commit since `c261db3` does. Releases older than that, including the pre-pipeline production commit `c126503`, are refused. Use the emergency procedure below with their `rollback-*` image tag instead.

**Emergency, on the VPS (as `DEPLOY_RUN_AS`), without GitHub:**

```bash
cd /srv/cursor-sync
OLD=<previous full sha>; SHORT=${OLD:0:7}
B=/opt/cursor-sync/backups/<backup dir>
git checkout --detach --force "$OLD"
install -m 600 "$B/env" .env
API_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$(docker compose -f docker-compose.prod.yml ps -q api)")
WEB_IMAGE=$(docker inspect --format '{{.Config.Image}}' "$(docker compose -f docker-compose.prod.yml ps -q web)")
docker tag "${API_IMAGE%:*}:rollback-$SHORT" "$API_IMAGE"
docker tag "${WEB_IMAGE%:*}:rollback-$SHORT" "$WEB_IMAGE"
docker compose -f docker-compose.prod.yml up -d --no-deps --no-build --force-recreate api web
curl -fsS http://127.0.0.1:8110/health
```

(`${IMAGE%:*}` assumes the image reference has an explicit tag. For compose's default untagged names such as `cursor-sync-api`, use the name as is.) List the available rollback tags with `docker image ls --filter 'reference=*:rollback-*'`.

## Database restore

The deploy never restores the database automatically. Migrations are expected to be additive, so the old app keeps working against the newer schema. Restoring a dump discards every write since the backup, so it is a DBA decision. Prefer a forward fix or a targeted reverse script reviewed by DBA.

Each backup is `$BACKUP_DIR/<UTC ts>-<old short sha>/db.dump.gz` (a gzip of a `pg_dump --format=custom` dump). Inspect it first:

```bash
cd /srv/cursor-sync
B=/opt/cursor-sync/backups/<backup dir>
gzip -dc "$B/db.dump.gz" | docker compose -f docker-compose.prod.yml exec -T postgres pg_restore --list | head
```

Recommended: restore into a scratch database, verify, then decide.

```bash
docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'createdb -U "$POSTGRES_USER" restore_check'
gzip -dc "$B/db.dump.gz" | docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d restore_check --no-owner --exit-on-error'
```

Full in-place restore, only with DBA sign-off, during a maintenance window, with the API stopped so no writes are lost mid-restore:

```bash
docker compose -f docker-compose.prod.yml stop api
gzip -dc "$B/db.dump.gz" | docker compose -f docker-compose.prod.yml exec -T postgres sh -c 'pg_restore -U "$POSTGRES_USER" -d "${POSTGRES_DB:-$POSTGRES_USER}" --clean --if-exists --no-owner --single-transaction --exit-on-error'
docker compose -f docker-compose.prod.yml start api
```

The restored `schema_migrations` matches the dump, so the next deploy re-applies whatever was applied after the backup.

## Logs and files on the VPS

- Deploy logs: `$LOG_DIR/<UTC ts>-deploy-<pid>.log` (`<ts>-baseline-<pid>.log` for baselines). The path is printed as `log_file` in the job summary.
- Wrapper audit trail: `journalctl -t cursor-sync-deploy`.
- Backups: `$BACKUP_DIR/<UTC ts>-<old short sha>/` with `db.dump.gz`, `env`, `docker-compose.prod.yml`, `deploy-info`. The newest `BACKUP_KEEP` are kept.
- Rollback images: `<image>:rollback-<short sha>`. The newest `ROLLBACK_IMAGE_KEEP` per image are kept.

## Web image serving

`apps/web/Dockerfile` builds the SPA with `npm run build -w @cursor-sync/web`. That runs `scripts/generate-security-headers.mjs`, which renders `apps/web/nginx.conf` from `apps/web/nginx.conf.template`, filling the CSP `connect-src` from the build's `VITE_API_URL`. The runtime stage copies that generated file (`COPY --from=build /app/apps/web/nginx.conf`) to `/etc/nginx/conf.d/default.conf`. nginx listens on port 80 in the container, which the prod compose maps to `127.0.0.1:3110`. The committed `apps/web/nginx.conf` is not used by the image. It is a stale copy without security headers, and it is listed in `.gitignore` while still tracked, so any local build rewrites it.

## Local checks

```bash
shellcheck -x scripts/*.sh tests/deploy/stubs/*
actionlint
bats tests/deploy
```

`tests/deploy` runs `deploy-prod.sh` and the wrapper against fixture git repositories (a local bare `origin` with `main` and a side branch) and PATH shims for `docker` and `curl` that simulate the compose project, Postgres and the health endpoints.
