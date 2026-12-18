#!/usr/bin/env bats

setup() {
  ROOT="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  # shellcheck source=helpers.sh
  source "$BATS_TEST_DIRNAME/helpers.sh"
  export PATH="$ROOT/tests/stubs:${PATH}"
  BIN="$ROOT/bin/homelab-backup"
  export CURL_LOG="$BATS_TEST_TMPDIR/curl.log"
  export CURL_BODY_LOG="$BATS_TEST_TMPDIR/curl.body"
  export DOCKER_LOG="$BATS_TEST_TMPDIR/docker.log"
  : >"$CURL_LOG"
  : >"$CURL_BODY_LOG"
  : >"$DOCKER_LOG"
}

@test "version and help do not need a config file" {
  run "$BIN" version
  [ "$status" -eq 0 ]
  [ "$output" = "0.1.0" ]
  run "$BIN" help
  [ "$status" -eq 0 ]
  [[ "$output" == *'restore-drill'* ]]
  [[ "$output" == *'restore-dry-run'* ]]
  run "$BIN" nosuch
  [ "$status" -eq 1 ]
}

@test "notify-test posts without printing the token into the log" {
  base="$BATS_TEST_TMPDIR/lab"
  seed_lab "$base"
  export_lab_env "$base"
  run "$BIN" notify-test
  [ "$status" -eq 0 ]
  grep -q 'Title: homelab-backup ok' "$CURL_LOG"
  grep -q 'homelab-backup notify test' "$CURL_BODY_LOG"
  ! grep -q 'test-token' "$base/state/homelab-backup.log"
  ! grep -q 'test-password-not-real' "$base/state/homelab-backup.log"
}

@test "a world-readable password file is refused" {
  base="$BATS_TEST_TMPDIR/lab"
  seed_lab "$base"
  export_lab_env "$base"
  pw="$BATS_TEST_TMPDIR/password"
  printf 'world-readable-secret\n' >"$pw"
  chmod 644 "$pw"
  unset RESTIC_PASSWORD
  export RESTIC_PASSWORD_FILE="$pw"
  run "$BIN" backup
  [ "$status" -eq 1 ]
  [[ "$output" == *'mode 600'* ]]
  [[ "$output" != *'world-readable-secret'* ]]
}

@test "env files cannot run command substitution" {
  base="$BATS_TEST_TMPDIR/lab"
  seed_lab "$base"
  export_lab_env "$base"
  envfile="$BATS_TEST_TMPDIR/backup.env"
  marker="$BATS_TEST_TMPDIR/pwned"
  printf 'RESTIC_PASSWORD=$(touch %s)\n' "$marker" >"$envfile"
  chmod 600 "$envfile"
  unset RESTIC_PASSWORD
  export HOMELAB_BACKUP_ENV="$envfile"
  run "$BIN" notify-test
  [ "$status" -eq 1 ]
  [[ "$output" == *'command substitution'* ]]
  [ ! -e "$marker" ]
}

@test "restic is invoked with retention flags and without the password argument" {
  base="$BATS_TEST_TMPDIR/lab"
  seed_lab "$base"
  export_lab_env "$base"
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  export RESTIC_STUB_LOG="$BATS_TEST_TMPDIR/restic.log"
  cat >"$stub/restic" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${RESTIC_STUB_LOG:?}"
case "$1" in
  cat) exit 0 ;;
  backup)
    printf '%s\n' '{"message_type":"summary","snapshot_id":"abcdef1234567890","data_added":10,"total_duration":0.2}'
    ;;
  forget) exit 0 ;;
  *)
    printf 'unexpected restic %s\n' "$1" >&2
    exit 1
    ;;
esac
EOF
  chmod 755 "$stub/restic"
  export PATH="$stub:$PATH"
  run "$BIN" backup
  [ "$status" -eq 0 ]
  grep -q -- '--tag homelab-backup' "$RESTIC_STUB_LOG"
  grep -q -- '--exclude-caches' "$RESTIC_STUB_LOG"
  grep -q -- '--host homelab' "$RESTIC_STUB_LOG"
  grep -q -- '--keep-daily 1' "$RESTIC_STUB_LOG"
  grep -q -- '--prune' "$RESTIC_STUB_LOG"
  grep -q -- '--group-by host' "$RESTIC_STUB_LOG"
  ! grep -q 'test-password-not-real' "$RESTIC_STUB_LOG"
  ! grep -q 'db-secret-value' "$RESTIC_STUB_LOG"
  ! grep -q 'db-secret-value' "$base/state/homelab-backup.log"
}

@test "verify is listed in help and rejects bad arguments" {
  run "$BIN" help
  [ "$status" -eq 0 ]
  [[ "$output" == *'homelab-backup verify'* ]]
  [[ "$output" == *'--sample'* ]]
  [[ "$output" == *'--read-data-subset'* ]]

  run "$BIN" verify --sample 0
  [ "$status" -eq 1 ]
  [[ "$output" == *'positive integer'* ]]

  run "$BIN" verify --sample -3
  [ "$status" -eq 1 ]
  [[ "$output" == *'positive integer'* ]]

  run "$BIN" verify --sample abc
  [ "$status" -eq 1 ]
  [[ "$output" == *'positive integer'* ]]

  run "$BIN" verify --sample
  [ "$status" -eq 1 ]
  [[ "$output" == *'--sample needs a value'* ]]

  run "$BIN" verify --read-data-subset 'nope'
  [ "$status" -eq 1 ]
  [[ "$output" == *'--read-data-subset must look like'* ]]

  run "$BIN" verify --snapshot
  [ "$status" -eq 1 ]
  [[ "$output" == *'--snapshot needs a value'* ]]

  run "$BIN" verify --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown argument'* ]]

  run "$BIN" verify extra
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown argument'* ]]
}
