# homelab-backup

[![shellcheck](https://github.com/Svonja06/homelab-backup/actions/workflows/shellcheck.yml/badge.svg)](https://github.com/Svonja06/homelab-backup/actions/workflows/shellcheck.yml)

restic backups for a single-host Docker homelab: Vaultwarden, Immich, Mealie, and the compose/Caddy config. A daily systemd timer takes consistent database dumps, snapshots the files that are worth keeping, applies a retention policy, and tells ntfy whether the run worked. A weekly timer runs `restic check`.

**This is new tooling, written for the author's lab.** A December 2026 inventory of that lab found no restic, borg, or rclone jobs for these apps. Nothing here has been running unattended. The default paths follow that lab's layout (`/opt/homelab/<service>/`) so the job can be turned on after a restore drill. It is not a dump of a mature private backup system.

Built with Grok Build.

## What a run stores

| Target | Consistent copy | Files in the snapshot |
| --- | --- | --- |
| Vaultwarden | `sqlite3 VACUUM INTO` of the bind-mounted `db.sqlite3` | attachments, `rsa_key.pem`, `config.json`; not the live database, its `-wal`/`-shm`, or `icon_cache/` |
| Immich database | `pg_dumpall --clean --if-exists` inside the Postgres container | the SQL dump only |
| Immich library | none (files are the originals) | the library tree, without `thumbs/` or `encoded-video/` |
| Mealie | `VACUUM INTO` of `mealie.db` | the data directory (recipe images), not the live database |
| Compose and Caddy | none | `Caddyfile` and compose files, not `certs/` or `.env` |

`rsa_key.pem` is included on purpose. Vaultwarden cannot decrypt attachments without it. It stays inside the encrypted restic repository. It is gitignored here and must not be committed.

These are not in the default profile: Jellyfin and other media libraries, downloads, transcodes, thumbnail caches, TLS certificates, `.env`, and `SECRETS.md`. Immich's original photos are included because losing them hurts; set `immich-library.enabled: false` if you only want the database until you have disk for the library.

Dumps are taken first, then restic reads files. A database dump is consistent. A file written during the restic walk can still disagree with that dump by a few seconds. The tool does not stop containers.

## Architecture

```mermaid
flowchart TB
  timers["systemd timers<br/>daily backup · weekly check"]
  cli["homelab-backup"]
  timers --> cli

  subgraph dumps [Consistent dumps]
    vw["Vaultwarden SQLite<br/>VACUUM INTO"]
    mealie["Mealie SQLite<br/>VACUUM INTO"]
    pg["Immich Postgres<br/>pg_dumpall"]
  end

  subgraph files [File snapshot]
    lib["Immich library<br/>originals only"]
    att["Vaultwarden attachments<br/>and rsa_key.pem"]
    cfg["Caddyfile and compose files<br/>no .env, no certs"]
  end

  vw --> cli
  mealie --> cli
  pg --> cli
  lib --> cli
  att --> cli
  cfg --> cli

  cli --> repo[("restic repository<br/>encrypted")]
  cli --> ntfy["ntfy<br/>success and failure"]
  repo --> drill["restore-drill<br/>scratch directory"]
  repo --> verify["verify<br/>sample checksums"]
```

One snapshot per successful backup, tagged `homelab-backup`. The snapshot host field is `host_label` from the config (default `homelab`), not the machine hostname. restic still records the OS account that ran the job inside the encrypted metadata.

After the snapshot is written, `restic forget --prune` keeps 7 daily, 4 weekly, 6 monthly, and 1 yearly snapshot. Those numbers are defaults, not a policy the lab was already using. A failed backup does not prune. The weekly check runs `restic check` and, by default, reads a 5% sample of data packs. `homelab-backup verify` runs that same check and then checksums a few restored files. Nothing in this repository schedules `verify`. The weekly timer still runs `check` only.

ntfy gets a short success or failure message: snapshot id, target names, byte count, or the error line. The message does not include the restic password. The topic should be private. If ntfy is down after a good backup, the run still exits 0 and the log says the notification failed. A failed backup exits non-zero after it tries to notify.

## Layout

```text
bin/homelab-backup          backup, init, forget, prune-report, check, verify, restore, restore-dry-run, restore-drill
lib/                        config loader, dump hooks, notifications
scripts/verify.sh           same as: homelab-backup verify
scripts/prune-report.sh     same as: homelab-backup prune-report
scripts/restore-drill.sh    same as: homelab-backup restore-drill
systemd/                    daily backup timer, weekly check timer, manual forget service
backup.example.yml          paths, hooks, retention
.env.example                repository, password, ntfy
docs/restore-drill.md       drill checklist and a manual restore
```

## Requirements

- Linux, systemd, Docker (for the Immich dump)
- bash 5, Python 3 with PyYAML (`python3-yaml` on Debian/Ubuntu, `python-yaml` on Arch)
- restic 0.16 or newer, sqlite 3.27 or newer (`VACUUM INTO`), curl, flock

```bash
# Debian or Ubuntu
sudo apt install restic sqlite3 python3-yaml curl
# Arch
sudo pacman -S restic sqlite python-yaml curl
```

## Configure

```bash
sudo install -d -m 0750 /etc/homelab-backup /var/lib/homelab-backup
sudo cp backup.example.yml /etc/homelab-backup/backup.yml
sudo cp .env.example /etc/homelab-backup/backup.env
sudo chmod 600 /etc/homelab-backup/backup.env
```

Edit the yaml so every path matches a real bind mount. Edit the env file and replace `change-me`. Point `NTFY_URL` at your ntfy server (`https://ntfy.example` is only a placeholder). Leave `IMMICH_DB_PASSWORD` empty when the database container trusts local connections, which is the usual compose setup. The dump passes `--no-password` so a missing password fails the job instead of waiting at a prompt.

`RESTIC_REPOSITORY` overrides `restic.repository`. Use a local directory for the first drill. Remote restic backends (`rest:`, `s3:`, `sftp:`, `rclone:`) work too. Do not put a password in the repository URL.

The repository directory, the staging directory, and `homelab_root` must not overlap. A local repo next to staging is fine:

```text
/var/lib/homelab-backup/repo
/var/lib/homelab-backup/staging
/opt/homelab
```

Install the command so the systemd units can find it. The script locates `lib/` relative to its own directory, including through the symlink:

```bash
sudo install -d /usr/local/lib/homelab-backup/bin /usr/local/lib/homelab-backup/lib
sudo install -m 0755 bin/homelab-backup /usr/local/lib/homelab-backup/bin/homelab-backup
sudo install -m 0644 lib/common.sh lib/notify.sh lib/hooks.sh lib/commands.sh lib/load_config.py \
  /usr/local/lib/homelab-backup/lib/
sudo ln -sfn /usr/local/lib/homelab-backup/bin/homelab-backup /usr/local/bin/homelab-backup
sudo install -m 0644 systemd/homelab-backup.service systemd/homelab-backup.timer \
  systemd/homelab-backup-check.service systemd/homelab-backup-check.timer \
  systemd/homelab-backup-forget.service /etc/systemd/system/
```

The units run as root because they read every data directory and talk to the Docker socket. They are not tightly sandboxed. `PrivateTmp=true` and `NoNewPrivileges=true` are set. `Nice=19` and idle I/O keep a library walk from taking over a machine that is also a desktop.

## First run

Do this before enabling the timer.

```bash
sudo homelab-backup init
sudo homelab-backup backup
sudo homelab-backup check
sudo homelab-backup verify
sudo homelab-backup restore-drill
sudo systemctl daemon-reload
sudo systemctl enable --now homelab-backup.timer homelab-backup-check.timer
systemctl list-timers 'homelab-backup*'
```

`verify` is part of that manual sequence. It is not a systemd unit. Enabling the timers above still runs the daily backup and the weekly `check` only. From a git checkout the same verify command is `scripts/verify.sh`.

`backup` initializes nothing by itself. `forget` is also `systemctl start homelab-backup-forget.service` if you want to prune without a new snapshot. A successful backup already prunes. `prune-report` shows what that policy would keep or remove and does not change the repository.

## Prune report

`prune-report` (or `scripts/prune-report.sh`) runs `restic forget --dry-run --json` with the same `--tag`, `--host`, `--group-by`, and `--keep-*` flags as `forget`. The restic invocation stays a dry run. The report prints the policy in effect, snapshots restic would keep and why, snapshots that would be removed, and counts. `--format` is `table` (default), `markdown`, or `json`. The host field in the report is the configured `host_label`.

```bash
homelab-backup prune-report
homelab-backup prune-report --format markdown
scripts/prune-report.sh --format json
homelab-backup prune-report --notify
```

Example table, with synthetic snapshot ids:

```text
prune report (dry-run)
host_label: homelab
tag: homelab-backup
policy: keep_daily=7 keep_weekly=4 keep_monthly=6 keep_yearly=1

keep 1 snapshots:
ID         Time                             Reasons
aaaaaaaa   2026-12-20T03:00:00.000000000Z   daily snapshot, weekly snapshot, monthly snapshot, yearly snapshot

remove 1 snapshots:
ID         Time
bbbbbbbb   2026-12-19T03:00:00.000000000Z

counts: keep 1, remove 1, total 2
```

The command is read-only. It leaves repository locks alone and writes nothing to the repository. A missing repository or a restic failure prints a clear error and exits non-zero. ntfy stays quiet unless you pass `--notify`, which sends the same summary.

A manual shell, without systemd, can load the env file the same way the tool does (keys are an allow-list, command substitution is rejected):

```bash
HOMELAB_BACKUP_ENV=/etc/homelab-backup/backup.env homelab-backup backup
```

From a git checkout, `./bin/homelab-backup` works without installing. Point `HOMELAB_BACKUP_CONFIG` at a copy of the example whose `homelab_root` is a tree you can throw away, and point `RESTIC_REPOSITORY` at an empty directory.

## Restore

`restore-dry-run` lists the newest snapshot and writes nothing.

`restore --target /var/tmp/homelab-restore` extracts that snapshot. The target must be an absolute path, empty, and outside the live homelab tree. The tool refuses `/`, `homelab_root`, the state directory, and the staging directory.

`verify` (or `scripts/verify.sh`) sits between `check` and `restore-drill`. `check` asks restic whether the repository is consistent and, when `check.read_data_subset` is set, reads that fraction of pack data. `verify` runs the same check, then restores at most `--sample` regular files (default 5) into a mode 700 scratch directory and compares SHA-256 checksums. The sample is stable: when the snapshot has more files than the sample size, verify takes paths spaced evenly through the sorted list, including the first and the last. `restore-drill` is still the full extract, with sqlite integrity, the Postgres dump header, and the secret and cache checks.

```bash
homelab-backup verify
homelab-backup verify --sample 10 --snapshot latest
scripts/verify.sh --keep
homelab-backup verify --read-data-subset 1/1
```

On the machine that was backed up, a sample file that is still a regular file at its original path is hashed from disk. A mismatch fails the run. Files under `staging_dir/dumps/` are not compared to the copy on disk: a successful backup deletes those dumps, and a later dump is a different file. Their checksum comes from `restic dump` of the snapshot. The same repository hash is used when the path is absent, including on a fresh host that only has the restic repository. `--read-data-subset` overrides `check.read_data_subset` for this run (`5%`, `1/10`, or a size such as `10M`). `--keep` leaves the scratch directory after a pass. A failed check stops before any restore. A failed restore or checksum leaves the directory and prints its path.

`restore-drill` extracts into a scratch directory, checks sqlite integrity, checks the Postgres dump header, checks that configured paths came back, checks that `.env` and thumbnail caches did not, and deletes the scratch directory when that passes. `--keep` leaves the directory for you to inspect. Delete it afterwards. It contains a copy of the vault.

The manual steps for putting a dump back into Vaultwarden, Immich, Mealie, or Caddy are in [docs/restore-drill.md](docs/restore-drill.md). Loading Immich's SQL into Postgres is left as a manual step. `pg_dumpall --clean` drops objects. Practice on a scratch database.

## Notifications

| Event | ntfy |
| --- | --- |
| backup, forget, or check succeeded | priority low, when `notify.on_success` is true |
| prune-report succeeded | only with `--notify`, priority low |
| those commands failed | priority high, when `notify.on_failure` is true |
| restore drill failed | priority high |
| verify failed | priority high |
| `notify-test` | always sends, so you can prove the topic before the first backup |

```bash
homelab-backup notify-test
```

Unset `NTFY_URL` to skip notifications. The backup still runs.

## Tests

The tests build a throwaway sqlite tree and a local restic repository. They never open a real Vaultwarden or Immich volume. `docker` and `curl` are stubs, so CI does not need a Docker daemon or a network call to ntfy.

```bash
make check
```

That runs shellcheck, pytest, and bats.

## License

MIT. See [LICENSE](LICENSE).
