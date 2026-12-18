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

@test "verify checks the repository, matches sample checksums, and removes the scratch directory" {
  scratch="$BATS_TEST_TMPDIR/scratch"
  mkdir -p "$scratch"
  export TMPDIR="$scratch"
  run "$ROOT/scripts/verify.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *'pass  restic check'* ]]
  [[ "$output" == *'(live)'* ]]
  [[ "$output" == *'(repository)'* ]]
  [[ "$output" == *'verify passed'* ]]
  [[ "$output" != *'mismatch'* ]]
  [[ "$output" != *'verify failed'* ]]
  passes="$(printf '%s\n' "$output" | grep -c '^pass  sha256 ' || true)"
  [ "$passes" -eq 5 ]
  [ -z "$(find "$scratch" -name 'homelab-backup-verify.*' -print -quit)" ]
  unset TMPDIR
}

@test "verify --sample is bounded and stable, and --keep leaves a mode 700 directory" {
  scratch="$BATS_TEST_TMPDIR/scratch"
  mkdir -p "$scratch"
  export TMPDIR="$scratch"
  run "$BIN" verify --sample 1
  [ "$status" -eq 0 ]
  line1="$(printf '%s\n' "$output" | grep '^pass  sha256 ')"
  [ -n "$line1" ]
  [ "$(printf '%s\n' "$line1" | wc -l)" -eq 1 ]
  [ -z "$(find "$scratch" -name 'homelab-backup-verify.*' -print -quit)" ]

  run "$BIN" verify --sample 1 --keep --snapshot latest
  [ "$status" -eq 0 ]
  line2="$(printf '%s\n' "$output" | grep '^pass  sha256 ')"
  [ "$line1" = "$line2" ]
  dir="$(printf '%s\n' "$output" | sed -n 's/^verify passed (\(.*\))$/\1/p')"
  [ -d "$dir" ]
  [ "$(stat -c '%a' "$dir")" = "700" ]
  [ -z "$(find "$dir" -perm /077 -print -quit)" ]
  rm -rf -- "$dir"
  unset TMPDIR
}

@test "verify --snapshot accepts an explicit id and rejects a bad id" {
  id="$(restic snapshots --json --latest 1 --tag homelab-backup --host homelab | python3 -c 'import json,sys; print(json.load(sys.stdin)[-1]["id"])')"
  run "$BIN" verify --snapshot "$id" --sample 1
  [ "$status" -eq 0 ]
  [[ "$output" == *'verify passed'* ]]

  run "$BIN" verify --snapshot 'not-a-snapshot' --sample 1
  [ "$status" -eq 1 ]
  [[ "$output" == *'pass  restic check'* ]]
  [[ "$output" == *'snapshot id must be hex or latest'* ]]
  [[ "$output" != *'verify passed'* ]]
}

@test "a modified source file fails verification and keeps the scratch directory" {
  photo="$BATS_FILE_TMPDIR/lab/homelab/immich/library/upload/photo.txt"
  cp -- "$photo" "$BATS_TEST_TMPDIR/photo.bak"
  printf 'tampered\n' >>"$photo"
  run "$BIN" verify --sample 100
  status_save="$status"
  cp -- "$BATS_TEST_TMPDIR/photo.bak" "$photo"
  [ "$status_save" -eq 1 ]
  [[ "$output" == *'fail  sha256 mismatch'*'photo.txt (live)'* ]]
  dir="$(printf '%s\n' "$output" | sed -n 's/^verify failed; scratch copy kept at //p')"
  [ -n "$dir" ]
  [ -d "$dir" ]
  [ "$(stat -c '%a' "$dir")" = "700" ]
  rm -rf -- "$dir"
}

@test "missing files and staging dumps are verified against the repository" {
  base="$BATS_FILE_TMPDIR/lab"
  home="$base/homelab"
  dump="$base/state/staging/dumps/immich.sql"
  mkdir -p -- "$(dirname -- "$dump")"
  printf 'not-the-snapshot\n' >"$dump"
  mv -- "$home" "${home}.aside"
  run "$BIN" verify --sample 100
  status_save="$status"
  mv -- "${home}.aside" "$home"
  rm -rf -- "$base/state/staging/dumps"
  dir="$(printf '%s\n' "$output" | sed -n 's/^verify failed; scratch copy kept at //p')"
  if [[ -n "$dir" ]]; then
    rm -rf -- "$dir"
  fi
  [ "$status_save" -eq 0 ]
  [[ "$output" == *'immich.sql (repository)'* ]]
  [[ "$output" != *'(live)'* ]]
  [[ "$output" == *'verify passed'* ]]
}

@test "restic check failure stops verify before a sample restore" {
  scratch="$BATS_TEST_TMPDIR/scratch"
  mkdir -p "$scratch"
  export TMPDIR="$scratch"
  run "$BIN" verify --read-data-subset 9/1 --sample 1
  [ "$status" -eq 1 ]
  [[ "$output" == *'restic check failed'* ]]
  [[ "$output" != *'verify passed'* ]]
  [[ "$output" != *'pass  sha256 '* ]]
  [ -z "$(find "$scratch" -name 'homelab-backup-verify.*' -print -quit)" ]
  unset TMPDIR
}

@test "verify rejects an invalid sample size and unknown flags" {
  run "$BIN" verify --sample 0
  [ "$status" -eq 1 ]
  [[ "$output" == *'positive integer'* ]]

  run "$BIN" verify --sample abc
  [ "$status" -eq 1 ]
  [[ "$output" == *'positive integer'* ]]

  run "$BIN" verify --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown argument: --bogus'* ]]
}
