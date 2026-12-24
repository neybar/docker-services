# Dolt (Beads server)

Shared Dolt sql-server for `bd` (Beads) on several machines: `dolthub/dolt-sql-server:2.9.1`, MySQL protocol, TLS
required, no Traefik/Authelia. Restore: [RESTORE.md](RESTORE.md). Bring-up on a fresh host: `REBUILD.md` §7. Rules for
agents (claiming, credentials): `AGENTS.md`, "Beads in this repo", and `dolt/AGENTS.md`.

## Network

- Goal: **zero outside access**. `:3307` is published on every host address (`AGENTS.md` hard rule 4: no host IPs in
  compose). The router does not forward 3307; clients off the LAN (e.g. grokbot) connect only over Tailscale or VPN.
  The tailnet ACL decides which tailnet devices reach it (grokbot-box, `tag:grokbot`: orcrist tcp 22/445/3307). TLS
  and per-user passwords are required on every connection.
- Clients use `dolt.<domain>`: a DNS-only CNAME to `orcrist.<domain>` (A record: orcrist's private LAN address, so it
  resolves publicly but is reachable only from the LAN), covered by the `*.<domain>`
  wildcard cert. It may be repointed, so clients never hardcode `orcrist`. Tailscale clients connect to orcrist's Tailscale address
  with TLS server name `dolt.<domain>` (an `/etc/hosts` entry), never skip-verify.

## Config stays on the NAS, not in git

NFS volume `dolt_config` (`:/volume1/docker/dolt`, CIFS on the host at `/mnt/docker/dolt`) holds `servercfg/`, `init/`,
`certs/` and `backups/`. Compose mounts each one by volume `subpath` at the path the image reads:
`/etc/dolt/servercfg.d`, `/docker-entrypoint-initdb.d` and `/certs` read-only, and `/backups`.

This directory (`dolt/`) holds **templates** only (`servercfg/config.yaml`, `init/01-beads-user.sh`), copied by hand
like `kometa/config.yml.example`, because the repo is public and live config can be identifying.

- A merged template change does **not** deploy: copy it to the NAS, then `docker compose restart dolt`.
- Drift cannot pass silently: `deploy.sh` refuses to deploy (before touching any container) and `validate-dolt.sh`
  fails while `servercfg/config.yaml` or `init/01-beads-user.sh` on the NAS differs from its template, and both print
  the `diff`/`cp` commands (`scripts/lib/dolt-nas.sh`, read-only). A PR that changes a template therefore fails its
  `dolt` integration check, and its merge deploy, until the NAS copy is updated.

## Data

`$NVME_DIR/dolt/data` → `/var/lib/dolt` (local NVMe; `REBUILD.md` §5). That is the image's `VOLUME`, and its entrypoint
hardcodes `/var/lib/dolt/.init_completed`. A hydra-style nested `data_dir` made every start look like a first run. Init
(`01-beads-user.sh`) runs only while that marker is missing. Losing the directory loses every Beads database until it
is restored from `/mnt/docker/dolt/backups`.

## Entrypoint guard

Inline in compose, then `exec tini -- docker-entrypoint.sh`. Whenever `servercfg.d` does not hold exactly one `*.yaml`,
the image starts on its defaults: plaintext on `0.0.0.0`, with the existing users. The guard refuses to start unless
these exist: `config.yaml` with `require_secure_transport: true`, both PEMs, and, on a first start, the init script.

## Certs

`dolt-certs.sh` (task-scheduler, at its start and daily at 00:20) dumps the wildcard from `acme.json` into `certs/` and
restarts dolt only when the cert changed. The restart is `POST /containers/dolt/restart` through the socket proxy:
`CONTAINERS=1` and `POST=1` allow it, `EXEC` is off.

## Users and privileges

- The password is `DOLT_BEADS_PASSWORD` (`openssl rand -hex 32`, hex only), the compose secret `dolt_beads_password`,
  not a container env var.
- The users are `beads@'192.168.0.%'` and `beads@'100.%'`. MySQL host patterns cannot express Tailscale's
  `100.64.0.0/10`, so `100.%` is wider.
- `beads` has no `*.*` grants: Dolt 2.6.1 ignores database-name wildcards, and a global grant can `UPDATE mysql.user`
  and move `root` off localhost (verified).
- `./scripts/dolt-add-db.sh <prefix>` creates one database and grants it
  `SELECT, INSERT, UPDATE, DELETE, CREATE, DROP, ALTER, INDEX, REFERENCES, EXECUTE, CREATE VIEW, SHOW VIEW`
  (bd's migrations create views; without `CREATE VIEW` init
  stops at migration 0017). `bd init --external` against that pre-created database is verified (bd 1.3.2, database
  `ds`).
- `secure_file_priv=/secure-priv` (empty tmpfs), because otherwise `LOAD_FILE` can read the secret.

## bd clients

Upstream is `gastownhall/beads` (`steveyegge/beads` redirects there). Every client stays on the same bd version
(currently 1.4.2, schema 74). Check `command -v bd` and `bd version` on each client, including bots and hooks.

- Per user: `BEADS_DOLT_SERVER_{MODE=1,HOST=dolt.<domain>,PORT=3307,USER=beads,TLS=1}` and `BEADS_DOLT_AUTO_START=0`.
  `TLS=1` verifies the cert against `HOST`. Set the verified host and port in the user
  environment before first use in a workspace. Beads 1.4.2 requires private confirmation
  of the destination before sending credentials. For noninteractive clients, pin
  `dolt.port: 3307` in `~/.config/bd/config.yaml` and verify a read from each workspace.
- Day-to-day commands read the password from `~/.config/beads/credentials` (mode 600, `[dolt.<domain>:3307]` then
  `password = …`).
- `bd init` ignores that file: pass `BEADS_DOLT_PASSWORD` inline for the init run only.
- `BEADS_DOLT_CREDENTIAL_COMMAND` is **not** a password command: in 1.3.2 its output is sent as the MySQL *username*,
  which would put the password in the server's `Access denied` errors.
- bd sends usage metrics by default; run `bd metrics off` per user.

### Check versions during maintenance

Run `./scripts/check-dolt-versions.sh` from the deployment checkout with Docker, jq, GitHub CLI
and the configured Beads client. The check creates fresh temporary workspaces.
Supply `BEADS_DOLT_SERVER_HOST`, `BEADS_DOLT_SERVER_PORT` and `BEADS_DOLT_SERVER_TLS`
from the trusted user environment even when existing projects already work. Set `BD` to test a staged binary. It compares installed
versions with upstream releases and checks a read against each database. A nonzero exit
means review the output. It never applies updates. Run it whenever maintaining the homelab
and before accepting a client upgrade on any machine.

### Schema migrations

Dolt image upgrades and Beads schema changes are separate operations. A newer server
image alone cannot fix a Beads schema mismatch. The 1.3.4 to 1.4.2 transition upgraded
schema 66 to 74. Older clients will refuse the upgraded databases.

1. Inventory interactive clients, hooks, bots and scheduled jobs. Stage the same verified
   Beads release everywhere and retain the prior binary. Arrange a write freeze and
   a single operator. Keep old clients available until the freeze.
2. Before merging the image bump, pause writers and run `./scripts/dolt-prebackup.sh`.
   Preserve a dated, access-restricted copy of the native backups, SQL and grants outside
   the nightly overwrite path. Record schema versions, issue counts and memory checks.
   Restore and rehearse on an isolated network with no production credentials. Dolt
   needs a writable copy of the snapshot for its lock file. See [RESTORE.md](RESTORE.md).
3. Have the owner merge the reviewed image update. Wait for deployment, run
   `./scripts/validate-dolt.sh` and confirm the old client can still read every project.
   Stop here on failure. Do not combine a broken server rollout with schema changes.
4. Switch clients together. Use each project’s own configured workspace and confirm the server
   and database name before every migration. Direct connections reject `--database`. As the designated operator only, run
   `bd migrate schema --force` once per database. Never persist
   `BD_ALLOW_REMOTE_MIGRATE`. Stop on the first error and keep writers paused.
5. Verify actual schema versions with the version check, compare issue and memory records,
   and run `bd ready` and `bd memories` in each workspace. Check hooks and client versions
   before resuming writes. Update the recorded client pin here and in `AGENTS.md`.
6. If rollback is necessary, keep writes frozen, preserve the failed state, and restore
   pre-upgrade native snapshots with the previous image and matching clients. Validate
   grants, TLS and project reads before restarting jobs. Reverting only the image does
   not reverse schema changes. After writes resume, reconcile newer data before any restore.

## Backup

`scripts/dolt-prebackup.sh` overwrites `backups/` on the NAS (latest only): a native `dolt_backup`, a SQL dump and a
grants transcript. It runs from jalance's crontab at 03:00 America/Denver (`REBUILD.md` §1). It is not in
task-scheduler because it needs `docker exec`, and socket-proxy `EXEC` stays off. Contents and restore:
[RESTORE.md](RESTORE.md).

## Validation

Run `./scripts/validate-dolt.sh` after changes touching Dolt, its NAS config or its certs. It checks: healthy; TLS
verifies for `dolt.<domain>` on the LAN and Tailscale addresses; plaintext and remote `root` rejected; `beads` logs in over
verified TLS; init did not rerun; the NAS `servercfg/config.yaml` and `init/01-beads-user.sh` match `dolt/`.

Its MySQL client is a pinned image run with `docker run --rm --network host`; it also does the TLS check
(`VERIFY_IDENTITY` with a non-existent user: `Access denied` means the handshake verified).
`openssl s_client -starttls mysql` does not handshake with Dolt (`MySQL packet too short`) yet prints `Verify return code: 0 (ok)`, so it
cannot be used.
