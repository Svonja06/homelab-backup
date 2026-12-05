#!/usr/bin/env bats

setup_file() {
  set -euo pipefail
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export ROOT
  # shellcheck source=helpers.sh
  source "$BATS_TEST_DIRNAME/helpers.sh"
  export PATH="$ROOT/tests/stubs:${PATH}"
  export CURL_LOG="$BATS_FILE_TMPDIR/curl.log"
  export CURL_BODY_LOG="$BATS_FILE_TMPDIR/curl.body"
  export DOCKER_LOG="$BATS_FILE_TMPDIR/docker.log"
  : >"$CURL_LOG"
  : >"$CURL_BODY_LOG"
  : >"$DOCKER_LOG"
  seed_lab "$BATS_FILE_TMPDIR/lab"
  export_lab_env "$BATS_FILE_TMPDIR/lab"
  "$ROOT/bin/homelab-backup" init
  "$ROOT/bin/homelab-backup" backup
  cp "$CURL_BODY_LOG" "$BATS_FILE_TMPDIR/first.body"
  cp "$DOCKER_LOG" "$BATS_FILE_TMPDIR/first.docker"
}

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  # shellcheck source=helpers.sh
  source "$BATS_TEST_DIRNAME/helpers.sh"
  export PATH="$ROOT/tests/stubs:${PATH}"
  export CURL_LOG="$BATS_FILE_TMPDIR/curl.log"
  export CURL_BODY_LOG="$BATS_FILE_TMPDIR/curl.body"
  export DOCKER_LOG="$BATS_FILE_TMPDIR/docker.log"
  export_lab_env "$BATS_FILE_TMPDIR/lab"
  BIN="$ROOT/bin/homelab-backup"
}

@test "backup notifies success and omits secrets" {
  grep -q 'Title: homelab-backup ok' "$BATS_FILE_TMPDIR/curl.log"
  grep -q 'Priority: low' "$BATS_FILE_TMPDIR/curl.log"
  grep -q 'Authorization: Bearer test-token' "$BATS_FILE_TMPDIR/curl.log"
  grep -q 'backup ok' "$BATS_FILE_TMPDIR/first.body"
  grep -q 'snapshot:' "$BATS_FILE_TMPDIR/first.body"
  ! grep -q 'test-password-not-real' "$BATS_FILE_TMPDIR/first.body"
  ! grep -q 'db-secret-value' "$BATS_FILE_TMPDIR/first.body"
  ! grep -q 'test-token' "$BATS_FILE_TMPDIR/first.body"
  ! grep -q 'test-password-not-real' "$BATS_FILE_TMPDIR/lab/state/homelab-backup.log"
  ! grep -q 'db-secret-value' "$BATS_FILE_TMPDIR/lab/state/homelab-backup.log"
  ! grep -q 'test-token' "$BATS_FILE_TMPDIR/lab/state/homelab-backup.log"
  grep -q 'PGPASSWORD=db-secret-value' "$BATS_FILE_TMPDIR/first.docker"
  grep -q 'immich_postgres' "$BATS_FILE_TMPDIR/first.docker"
  # Dumps are removed after a successful backup so the vault is not left on disk.
  [ ! -d "$BATS_FILE_TMPDIR/lab/state/staging/dumps" ]
}

@test "snapshot keeps originals and drops caches, secrets, and live databases" {
  json="$(restic snapshots --json --latest 1 --tag homelab-backup --host homelab 2>/dev/null)"
  id="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])[-1]["id"])' "$json")"
  run restic ls "$id"
  [ "$status" -eq 0 ]
  [[ "$output" == *'/dumps/vaultwarden.sqlite3'* ]]
  [[ "$output" == *'/dumps/mealie.sqlite3'* ]]
  [[ "$output" == *'/dumps/immich.sql'* ]]
  [[ "$output" == *'/upload/photo.txt'* ]]
  [[ "$output" == *'/attachments/file.bin'* ]]
  [[ "$output" == *'/rsa_key.pem'* ]]
  [[ "$output" == *'/images/soup.txt'* ]]
  [[ "$output" == *'/Caddyfile'* ]]
  [[ "$output" != *'/thumbs/'* ]]
  [[ "$output" != *'/encoded-video/'* ]]
  [[ "$output" != *'/icon_cache/'* ]]
  [[ "$output" != *'/.env'* ]]
  [[ "$output" != *'/SECRETS.md'* ]]
  [[ "$output" != *'/tokens.json'* ]]
  [[ "$output" != *'/certs/'* ]]
  [[ "$output" != *'/db.sqlite3'* ]]
  [[ "$output" != *'/mealie.db'* ]]
  # restic records the configured label, not the machine hostname.
  run restic snapshots --json --latest 1
  [ "$status" -eq 0 ]
  [[ "$output" == *'"hostname":"homelab"'* ]]
}

@test "restic check samples repository data" {
  run "$BIN" check
  [ "$status" -eq 0 ]
  [[ "$output" == *'restic check ok'* ]]
  grep -q 'Title: homelab-backup ok' "$CURL_LOG"
}

@test "restore-dry-run lists the snapshot and writes nothing" {
  sentinel="$BATS_TEST_TMPDIR/not-written"
  run "$BIN" restore-dry-run --target "$sentinel"
  [ "$status" -eq 1 ]
  [[ "$output" == *'does not write'* ]]
  [ ! -e "$sentinel" ]
  run "$BIN" restore-dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *'no files will be written'* ]]
  [[ "$output" == *'vaultwarden.sqlite3'* ]]
  [[ "$output" == *'photo.txt'* ]]
  [[ "$output" != *'thumb.txt'* ]]
}

@test "restore refuses the live homelab tree and the filesystem root" {
  run "$BIN" restore --target /
  [ "$status" -eq 1 ]
  [[ "$output" == *'refusing to restore onto /'* ]]
  run "$BIN" restore --target "$BATS_FILE_TMPDIR/lab/homelab"
  [ "$status" -eq 1 ]
  [[ "$output" == *'homelab_root'* ]]
}

@test "restore drill keeps a consistent sqlite copy" {
  run "$ROOT/scripts/restore-drill.sh" --keep
  [ "$status" -eq 0 ]
  [[ "$output" == *'pass  vaultwarden sqlite integrity'* ]]
  [[ "$output" == *'pass  mealie sqlite integrity'* ]]
  [[ "$output" == *'pass  immich-postgres postgres dump header'* ]]
  [[ "$output" == *'pass  no .env, SECRETS.md, or tokens.json'* ]]
  [[ "$output" == *'restore drill passed'* ]]
  dir="$(printf '%s\n' "$output" | sed -n 's/^restore drill passed (\(.*\))$/\1/p')"
  [ -d "$dir" ]
  dump="$(find "$dir" -type f -name vaultwarden.sqlite3 -print -quit)"
  [ -n "$dump" ]
  rows="$(sqlite3 "$dump" "SELECT name FROM item ORDER BY id;")"
  [[ "$rows" == *'drill-row'* ]]
  [[ "$rows" == *'drill-row-wal'* ]]
  mealie="$(find "$dir" -type f -name mealie.sqlite3 -print -quit)"
  recipe="$(sqlite3 "$mealie" "SELECT name FROM recipe;")"
  [[ "$recipe" == *'drill-recipe'* ]]
  rm -rf -- "$dir"
}

@test "a second backup prunes to the newest daily snapshot" {
  printf 'more\n' >>"$BATS_FILE_TMPDIR/lab/homelab/immich/library/upload/photo.txt"
  run "$BIN" backup
  [ "$status" -eq 0 ]
  count="$(restic snapshots --json --tag homelab-backup --host homelab | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
  [ "$count" -eq 1 ]
  run "$BIN" forget
  [ "$status" -eq 0 ]
  count="$(restic snapshots --json --tag homelab-backup --host homelab | python3 -c 'import json,sys; print(len(json.load(sys.stdin)))')"
  [ "$count" -eq 1 ]
}

@test "a missing database fails before a new snapshot and notifies" {
  base="$BATS_TEST_TMPDIR/broken"
  export CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  export CURL_BODY_LOG="$BATS_TEST_TMPDIR/curl.body"
  export DOCKER_LOG="$BATS_TEST_TMPDIR/docker.log"
  : >"$CURL_LOG"
  seed_lab "$base"
  export_lab_env "$base"
  run "$BIN" init
  [ "$status" -eq 0 ]
  rm -f -- "$base/homelab/vaultwarden/data/db.sqlite3"
  run "$BIN" backup
  [ "$status" -eq 1 ]
  [[ "$output" == *'sqlite database not found'* ]]
  grep -q 'Priority: high' "$CURL_LOG"
  grep -q 'Title: homelab-backup failed' "$CURL_LOG"
  ! grep -q 'db-secret-value' "$CURL_BODY_LOG"
  count="$(restic snapshots --json | python3 -c 'import json,sys; print(len(json.load(sys.stdin) or []))')"
  [ "$count" -eq 0 ]
}
