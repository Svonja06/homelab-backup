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
  base="$BATS_TEST_TMPDIR/lab"
  seed_lab "$base"
  export_lab_env "$base"
  stub="$BATS_TEST_TMPDIR/bin"
  mkdir -p "$stub"
  export RESTIC_STUB_LOG="$BATS_TEST_TMPDIR/restic.log"
  export RESTIC_STUB_JSON="$ROOT/tests/fixtures/forget-keep-remove.json"
  export RESTIC_STUB_FORGET_EXIT=0
  : >"$RESTIC_STUB_LOG"
  cat >"$stub/restic" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${RESTIC_STUB_LOG:?}"
case "$1" in
  cat) exit 0 ;;
  forget)
    if [[ " $* " != *" --dry-run "* ]]; then
      printf 'restic stub: forget requires --dry-run\n' >&2
      exit 1
    fi
    if [[ " $* " == *" --prune "* ]]; then
      printf 'restic stub: forget must not pass --prune\n' >&2
      exit 1
    fi
    if [[ "${RESTIC_STUB_FORGET_EXIT:-0}" -ne 0 ]]; then
      printf 'restic stub: forget failed\n' >&2
      exit "${RESTIC_STUB_FORGET_EXIT}"
    fi
    cat "${RESTIC_STUB_JSON:?}"
    ;;
  *)
    printf 'unexpected restic %s\n' "$1" >&2
    exit 1
    ;;
esac
EOF
  chmod 755 "$stub/restic"
  export PATH="$stub:$PATH"
}

assert_dry_run_forget() {
  grep -q -- '--dry-run' "$RESTIC_STUB_LOG"
  grep -q -- '--json' "$RESTIC_STUB_LOG"
  grep -q -- '--tag homelab-backup' "$RESTIC_STUB_LOG"
  grep -q -- '--host homelab' "$RESTIC_STUB_LOG"
  grep -q -- '--group-by host' "$RESTIC_STUB_LOG"
  grep -q -- '--keep-daily 1' "$RESTIC_STUB_LOG"
  grep -q -- '--keep-weekly 1' "$RESTIC_STUB_LOG"
  grep -q -- '--keep-monthly 1' "$RESTIC_STUB_LOG"
  grep -q -- '--keep-yearly 1' "$RESTIC_STUB_LOG"
  ! grep -q -- '--prune' "$RESTIC_STUB_LOG"
  grep -- 'forget' "$RESTIC_STUB_LOG" | grep -q -- '--dry-run'
}

@test "prune-report is listed in help and scripts/prune-report.sh delegates" {
  run "$BIN" help
  [ "$status" -eq 0 ]
  [[ "$output" == *'homelab-backup prune-report'* ]]
  [[ "$output" == *'--format table|markdown|json'* ]]

  run "$ROOT/scripts/prune-report.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *'prune report (dry-run)'* ]]
  assert_dry_run_forget
}

@test "prune-report prints a table with policy, reasons, and counts" {
  run "$BIN" prune-report
  [ "$status" -eq 0 ]
  [[ "$output" == *'prune report (dry-run)'* ]]
  [[ "$output" == *'host_label: homelab'* ]]
  [[ "$output" == *'tag: homelab-backup'* ]]
  [[ "$output" == *'keep_daily=1 keep_weekly=1 keep_monthly=1 keep_yearly=1'* ]]
  [[ "$output" == *'keep 1 snapshots:'* ]]
  [[ "$output" == *'aaaaaaaa'* ]]
  [[ "$output" == *'daily snapshot, weekly snapshot'* ]]
  [[ "$output" == *'remove 1 snapshots:'* ]]
  [[ "$output" == *'bbbbbbbb'* ]]
  [[ "$output" == *'counts: keep 1, remove 1, total 2'* ]]
  [[ "$output" != *'backup-host'* ]]
  [[ "$output" != *'backup-user'* ]]
  [ ! -s "$CURL_LOG" ]
  assert_dry_run_forget
}

@test "prune-report --format markdown lists keep reasons and removals" {
  run "$BIN" prune-report --format markdown
  [ "$status" -eq 0 ]
  [[ "$output" == *'# Prune report'* ]]
  [[ "$output" == *'host_label: `homelab`'* ]]
  [[ "$output" == *'| `aaaaaaaa` |'* ]]
  [[ "$output" == *'daily snapshot, weekly snapshot'* ]]
  [[ "$output" == *'| `bbbbbbbb` |'* ]]
  [[ "$output" == *'Counts: keep 1, remove 1, total 2'* ]]
  [[ "$output" != *'backup-host'* ]]
  [[ "$output" != *'backup-user'* ]]
  assert_dry_run_forget
}

@test "prune-report --format json emits sanitized policy, snapshots, and counts" {
  json="$("$BIN" prune-report --format json 2>/dev/null)"
  python3 -c '
import json, sys
doc = json.loads(sys.argv[1])
assert doc["policy"]["host_label"] == "homelab"
assert doc["policy"]["tag"] == "homelab-backup"
assert doc["policy"]["keep_daily"] == 1
assert doc["counts"] == {"keep": 1, "remove": 1, "total": 2}
assert doc["keep"][0]["short_id"] == "aaaaaaaa"
assert doc["keep"][0]["reasons"] == ["daily snapshot", "weekly snapshot"]
assert doc["remove"][0]["short_id"] == "bbbbbbbb"
assert "hostname" not in doc["keep"][0]
assert "username" not in doc["keep"][0]
' "$json"
  [[ "$json" != *'backup-host'* ]]
  [[ "$json" != *'backup-user'* ]]
  assert_dry_run_forget
}

@test "prune-report handles a nothing-to-remove dry-run" {
  export RESTIC_STUB_JSON="$ROOT/tests/fixtures/forget-nothing-to-remove.json"
  run "$BIN" prune-report
  [ "$status" -eq 0 ]
  [[ "$output" == *'keep 1 snapshots:'* ]]
  [[ "$output" == *'aaaaaaaa'* ]]
  [[ "$output" == *'daily snapshot, weekly snapshot, monthly snapshot, yearly snapshot'* ]]
  [[ "$output" == *'remove 0 snapshots:'* ]]
  [[ "$output" == *'none'* ]]
  [[ "$output" == *'counts: keep 1, remove 0, total 1'* ]]
  [[ "$output" != *'bbbbbbbb'* ]]
  assert_dry_run_forget
}

@test "prune-report fails clearly when restic forget --dry-run fails" {
  export RESTIC_STUB_FORGET_EXIT=1
  run "$BIN" prune-report
  [ "$status" -eq 1 ]
  [[ "$output" == *'restic forget --dry-run failed'* ]]
  [[ "$output" != *'counts:'* ]]
  assert_dry_run_forget
}

@test "prune-report fails clearly when the repository is missing" {
  export RESTIC_REPOSITORY="$BATS_TEST_TMPDIR/missing-repo"
  cat >"$BATS_TEST_TMPDIR/bin/restic" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${RESTIC_STUB_LOG:?}"
printf 'unable to open repository\n' >&2
exit 1
EOF
  chmod 755 "$BATS_TEST_TMPDIR/bin/restic"
  run "$BIN" prune-report
  [ "$status" -eq 1 ]
  [[ "$output" == *'restic repository is not ready'* ]]
  [[ "$output" != *'counts:'* ]]
  ! grep -q -- 'forget' "$RESTIC_STUB_LOG"
}

@test "prune-report rejects unknown flags, extra args, and a bad format" {
  run "$BIN" prune-report --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown argument: --bogus'* ]]

  run "$BIN" prune-report extra
  [ "$status" -eq 1 ]
  [[ "$output" == *'unknown argument: extra'* ]]

  run "$BIN" prune-report --format yaml
  [ "$status" -eq 1 ]
  [[ "$output" == *'--format must be table, markdown, or json'* ]]

  run "$BIN" prune-report --format
  [ "$status" -eq 1 ]
  [[ "$output" == *'--format needs a value'* ]]
}

@test "prune-report --notify sends the summary and the default run does not" {
  run "$BIN" prune-report
  [ "$status" -eq 0 ]
  [ ! -s "$CURL_LOG" ]

  run "$BIN" prune-report --notify --format table
  [ "$status" -eq 0 ]
  grep -q 'Title: homelab-backup ok' "$CURL_LOG"
  grep -q 'counts: keep 1, remove 1, total 2' "$CURL_BODY_LOG"
  ! grep -q 'backup-host' "$CURL_BODY_LOG"
  ! grep -q 'test-password-not-real' "$CURL_BODY_LOG"
}
