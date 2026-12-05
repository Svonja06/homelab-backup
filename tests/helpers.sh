#!/usr/bin/env bash
# Fixtures for bats. Sourced from tests; not used in production.

seed_lab() {
  local base="$1"
  local home="$base/homelab"
  local state="$base/state"
  local repo="$base/repo"

  mkdir -p \
    "$home/vaultwarden/data/attachments" \
    "$home/vaultwarden/data/icon_cache" \
    "$home/immich/library/upload" \
    "$home/immich/library/thumbs" \
    "$home/immich/library/encoded-video" \
    "$home/mealie/data/images" \
    "$home/caddy/certs" \
    "$home/homepage" \
    "$state" \
    "$repo"

  printf 'SECRET_ENV=nope\n' >"$home/vaultwarden/data/.env"
  printf 'do-not-commit\n' >"$home/vaultwarden/data/SECRETS.md"
  printf 'not-a-real-key\n' >"$home/vaultwarden/data/rsa_key.pem"
  printf 'not-a-token\n' >"$home/vaultwarden/data/tokens.json"
  printf 'attachment-bytes\n' >"$home/vaultwarden/data/attachments/file.bin"
  printf 'icon\n' >"$home/vaultwarden/data/icon_cache/x.png"
  printf 'photo-original\n' >"$home/immich/library/upload/photo.txt"
  printf 'thumb-cache\n' >"$home/immich/library/thumbs/thumb.txt"
  printf 'transcode\n' >"$home/immich/library/encoded-video/movie.mp4"
  printf 'soup\n' >"$home/mealie/data/images/soup.txt"
  printf 'example.invalid {\n}\n' >"$home/caddy/Caddyfile"
  printf 'services: {}\n' >"$home/caddy/docker-compose.yml"
  printf 'cert\n' >"$home/caddy/certs/leaf.pem"
  printf 'compose\n' >"$home/vaultwarden/docker-compose.yml"
  printf 'compose\n' >"$home/immich/docker-compose.yml"
  printf 'compose\n' >"$home/mealie/docker-compose.yml"
  printf 'compose\n' >"$home/homepage/docker-compose.yml"

  sqlite3 "$home/vaultwarden/data/db.sqlite3" <<'SQL'
CREATE TABLE item (id INTEGER PRIMARY KEY, name TEXT);
INSERT INTO item (name) VALUES ('drill-row');
INSERT INTO item (name) VALUES ('drill-row-wal');
SQL
  sqlite3 "$home/mealie/data/mealie.db" <<'SQL'
CREATE TABLE recipe (id INTEGER PRIMARY KEY, name TEXT);
INSERT INTO recipe (name) VALUES ('drill-recipe');
SQL

  cat >"$base/backup.yml" <<EOF
homelab_root: ${home}
host_label: homelab
state_dir: ${state}
staging_dir: ${state}/staging
retention:
  keep_daily: 1
  keep_weekly: 1
  keep_monthly: 1
  keep_yearly: 1
  prune: true
check:
  read_data_subset: "5%"
notify:
  on_success: true
  on_failure: true
targets:
  - name: vaultwarden
    enabled: true
    hook: sqlite-vacuum
    sqlite_file: "{homelab_root}/vaultwarden/data/db.sqlite3"
    dump_name: vaultwarden.sqlite3
    paths:
      - "{homelab_root}/vaultwarden/data"
    excludes:
      - "**/db.sqlite3"
      - "**/db.sqlite3-wal"
      - "**/db.sqlite3-shm"
      - "**/icon_cache/**"
  - name: immich-postgres
    enabled: true
    hook: pg-dumpall
    container: immich_postgres
    database_user: postgres
    dump_name: immich.sql
    paths: []
  - name: immich-library
    enabled: true
    hook: none
    paths:
      - "{homelab_root}/immich/library"
    excludes:
      - "**/thumbs/**"
      - "**/encoded-video/**"
  - name: mealie
    enabled: true
    hook: sqlite-vacuum
    sqlite_file: "{homelab_root}/mealie/data/mealie.db"
    dump_name: mealie.sqlite3
    paths:
      - "{homelab_root}/mealie/data"
    excludes:
      - "**/mealie.db"
      - "**/mealie.db-wal"
      - "**/mealie.db-shm"
  - name: compose-config
    enabled: true
    hook: none
    paths:
      - "{homelab_root}/caddy"
      - "{homelab_root}/vaultwarden/docker-compose.yml"
      - "{homelab_root}/immich/docker-compose.yml"
      - "{homelab_root}/mealie/docker-compose.yml"
      - "{homelab_root}/homepage/docker-compose.yml"
    excludes: []
EOF
}

export_lab_env() {
  local base="$1"
  export HOMELAB_BACKUP_CONFIG="$base/backup.yml"
  export RESTIC_REPOSITORY="$base/repo"
  export RESTIC_PASSWORD='test-password-not-real'
  export NTFY_URL='http://ntfy.example'
  export NTFY_TOPIC='homelab-backup'
  export NTFY_TOKEN='test-token'
  export IMMICH_DB_PASSWORD='db-secret-value'
  export RESTIC_CACHE_DIR="$base/state/cache"
  mkdir -p "$RESTIC_CACHE_DIR"
  unset RESTIC_PASSWORD_FILE
  unset HOMELAB_BACKUP_ENV
}
