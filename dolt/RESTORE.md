# Dolt (Beads) restore

How the service is set up (NAS config, local data, guard, privileges, backup cron): [README.md](README.md). Bring-up on a fresh host: `REBUILD.md` §7.

Run everything from the deploy checkout on orcrist. Native restore was rehearsed in an isolated container. A full production rollback has not been exercised.

## What the backup holds

`scripts/dolt-prebackup.sh` overwrites `/mnt/docker/dolt/backups` (`/backups` in the container) every night. There is one generation only, with no dated copies:

- `native/<prefix>/`: `dolt_backup` mirror of each database (all branches and the working set). Branches deleted on the server disappear from it too.
- `sql/<prefix>.sql`: `dolt dump -r sql` of each database's working set.
- `grants.sql`: a `SHOW GRANTS` transcript for both `beads` hosts, plus `mysql.user`. It is a transcript to read, not a script to replay. Neither backup contains users.

`bd export --all --include-memories -o .beads/issues.jsonl` on a client is a human-readable issue export, not a backup.

## One database, server running (SQL dump)

```bash
./scripts/dolt-add-db.sh <prefix>     # empty database + grants, if it is gone
docker compose exec -T -w /var/lib/dolt/<prefix> dolt dolt sql < /mnt/docker/dolt/backups/sql/<prefix>.sql
```

This loses history: the dump is the working set only.

## Databases with history (native backup)

Restore into a new staging directory beside the live data, then stop the server before
swapping directories on the same filesystem. Use the configured `NVME_DIR` (see `REBUILD.md` §5).

```bash
D=/usr/local/docker/dolt      # $NVME_DIR/dolt
db=example_db                 # replace with the project database name
snapshot=/mnt/docker/dolt/backups/native   # select the intended backup generation
# Restore needs a writable LOCK file. Always stage a private copy, never mount
# the only backup writable. Use the prior image when rolling back a release.
stage=$(sudo mktemp -d "$D/restore.XXXXXX") || exit 1
sudo cp -R "$snapshot/$db" "$stage/snapshot" || exit 1
docker run --rm --network none --entrypoint dolt -w /restore \
  -v "$stage":/restore \
  dolthub/dolt-sql-server:2.9.1 backup restore file:///restore/snapshot "$db" || exit 1
docker compose stop dolt || exit 1
if sudo test -d "$D/data/$db"; then
  sudo mv "$D/data/$db" "$stage/previous" || exit 1
fi
sudo mv "$stage/$db" "$D/data/$db" || exit 1
docker compose up -d dolt
./scripts/dolt-add-db.sh "$db"        # re-grants beads; CREATE DATABASE IF NOT EXISTS is a no-op
```

Keep the staging path and previous database until recovery has been verified.

## Whole data directory lost

`$NVME_DIR/dolt/data` is empty, so the next start runs init, which creates `beads@'192.168.0.%'` and `beads@'100.%'` from the compose secret. Restore each `native/<prefix>` into `$NVME_DIR/dolt/data/<prefix>` as above while dolt is stopped. Then start dolt and run `./scripts/dolt-add-db.sh <prefix>` for each prefix. `root` is recreated by the image as `root@localhost` with no password.

## Users on an existing data directory

To re-create the `beads` users, or to apply a new `DOLT_BEADS_PASSWORD`, update `.env` and run `docker compose up -d --force-recreate dolt` to remount the secret. Init does not rerun, because `.init_completed` exists. Then:

```bash
docker compose exec -T dolt /docker-entrypoint-initdb.d/01-beads-user.sh
```

Finish with `./scripts/validate-dolt.sh`.
