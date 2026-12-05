# Restore drill

Run this before you enable the daily timer, and again about once a month. The drill proves that the latest snapshot can be extracted and that the database dumps open. It does not stop containers and it does not write into the live homelab tree. `restore` refuses a target inside `homelab_root`, the state directory, or the staging directory.

The snapshots were taken online. A dump is consistent for that database. Files copied after the dump (an attachment uploaded during the backup, a photo still being written) can disagree with the dump by a few seconds. That is the same window as a typical Docker volume backup. Stopping the app is stricter, and this drill does not do it for you.

## What you need

- `restic`, `sqlite3`, and the config used for the backup
- `RESTIC_REPOSITORY` and `RESTIC_PASSWORD` (or `RESTIC_PASSWORD_FILE`, mode 600)
- A scratch directory on a disk with enough free space for the restore. The drill chooses its own directory under `TMPDIR` or `/tmp` and removes it when the checks pass

## Automated drill

From a git checkout, with the env file loaded by systemd or by `HOMELAB_BACKUP_ENV`:

```bash
homelab-backup restore-drill
```

The same command is `scripts/restore-drill.sh` in this repository.

Pass lines include:

```text
pass  vaultwarden sqlite integrity
pass  immich-postgres postgres dump header
pass  mealie sqlite integrity
pass  restored caddy for compose-config
pass  no .env, SECRETS.md, or tokens.json in the snapshot
pass  no thumbnail, encoded-video, or icon cache files
restore drill passed
```

The scratch directory is deleted after a pass. `--keep` leaves it in place so you can inspect a row yourself. That directory contains a copy of the vault database. It is mode 700. Delete it when you are done.

```bash
homelab-backup restore-drill --keep
sqlite3 /tmp/homelab-backup-drill.*/.../dumps/vaultwarden.sqlite3 \
  "PRAGMA integrity_check; SELECT count(*) FROM sqlite_master;"
rm -rf /tmp/homelab-backup-drill.*
```

A failure leaves the scratch directory and, when ntfy is configured, sends a failure notification. The message includes the scratch path, not the contents of the vault.

List a snapshot without writing anything:

```bash
homelab-backup restore-dry-run
```

On restic 0.16 this prints `restic ls` output. It does not extract files. Later restic releases added `restore --dry-run`; this command stays on the list so the behavior does not depend on that flag.

## Checklist

| Step | What to do | Pass |
| --- | --- | --- |
| 1 | `homelab-backup restore-dry-run` | The list shows `vaultwarden.sqlite3`, `mealie.sqlite3`, `immich.sql`, a library file, and a compose file. It does not show `.env` or `thumbs/`. |
| 2 | `homelab-backup restore-drill` | The command prints `restore drill passed` and exits 0. |
| 3 | Optional `--keep` | `PRAGMA integrity_check` is `ok` on both sqlite dumps. `immich.sql` contains `PostgreSQL database cluster dump`. |
| 4 | Record the date | Write the snapshot id and the date in your own notes. Do not commit that note to this git repository. |

## Real restore

Practice the drill first. The steps below replace live data. They are manual on purpose.

Extract to a scratch directory the tool will accept (not the live tree):

```bash
homelab-backup restore --snapshot latest --target /var/tmp/homelab-restore
```

The snapshot keeps absolute paths, so files land under `/var/tmp/homelab-restore/` plus their original path. Dumps are under the configured `staging_dir`, in `dumps/`.

### Vaultwarden

1. Stop the Vaultwarden container.
2. Move the live `db.sqlite3`, `db.sqlite3-wal`, and `db.sqlite3-shm` aside.
3. Copy `dumps/vaultwarden.sqlite3` to `db.sqlite3`. Do not copy the `-wal` or `-shm` files.
4. Confirm `attachments/` and `rsa_key.pem` were restored next to it. Without `rsa_key.pem`, attachments cannot be decrypted.
5. `sqlite3 db.sqlite3 "PRAGMA integrity_check"` prints `ok`.
6. Start the container and open an item you already know.

### Immich

1. Stop the Immich server container. Leave Postgres stopped too until the library files are in place.
2. Restore the library directory (originals). Thumbnails and `encoded-video/` were not backed up; Immich regenerates them.
3. Start only the database container.
4. Load the dump the way the Immich backup docs describe, with `psql` against `immich.sql`. `pg_dumpall --clean` drops existing objects. Do this on a scratch database until you have done it once.
5. Start the rest of the stack and open an album.

### Mealie

1. Stop Mealie.
2. Replace `mealie.db` with `dumps/mealie.sqlite3`. Remove any `mealie.db-wal` and `mealie.db-shm`.
3. Restore the rest of the data directory (recipe images).
4. Start Mealie and open a recipe.

### Compose and Caddy

Copy the restored `Caddyfile` and compose files into place. Certificate files under `certs/` were excluded. Issue those again rather than expecting them to be in the snapshot.

## What this drill does not prove

- It does not log into Vaultwarden, Immich, or Mealie.
- It does not load `immich.sql` into Postgres.
- It does not measure how long a full library restore takes on your disk.

After the automated checks pass, do one manual open of each app on a scratch copy before you trust the job with the only copy of the vault.
