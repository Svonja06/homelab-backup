#!/usr/bin/env bash
# backup, retention, check, and restore commands. Sourced after the other libs.
# SPDX-License-Identifier: MIT

if [[ -z "${_HOMELAB_BACKUP_COMMON:-}" ]]; then
  # shellcheck source=lib/common.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
fi

# on_exit and notify read FAIL_DETAIL, NOTIFY_DONE, and WANT_NOTIFY_FAILURE.
# bin/homelab-backup sources notify.sh first; the guard makes this second load a no-op.
# shellcheck source=lib/notify.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/notify.sh"

reject_extra_args() {
  [[ $# -eq 0 ]] || die "unexpected argument: $1"
}

begin_command() {
  WANT_NOTIFY_FAILURE=1
  trap on_exit EXIT
  prepare_run "$HOMELAB_BACKUP_LIB"
  require_cmd restic
  require_password
}

resolve_snapshot() {
  local which="$1"
  local json id
  if [[ "$which" != "latest" ]]; then
    [[ "$which" =~ ^[0-9a-fA-F]{8,64}$ ]] || die "snapshot id must be hex or latest"
    printf '%s\n' "$which"
    return 0
  fi
  if ! json="$(restic snapshots --json --latest 1 --tag "$PRIMARY_TAG" --host "$HOST_LABEL" 2>"$STATE_DIR/snapshots.err")"; then
    die "could not list snapshots"
  fi
  if ! id="$(
    python3 -c 'import json,sys
snaps=json.loads(sys.argv[1])
if not snaps:
    raise SystemExit(1)
print(snaps[-1]["id"])' "$json"
  )"; then
    die "no snapshot for this host_label and tag"
  fi
  [[ "$id" =~ ^[0-9a-fA-F]{8,64}$ ]] || die "unexpected snapshot id"
  printf '%s\n' "$id"
}

apply_retention() {
  local -a prune_arg=()
  [[ "$PRUNE" == "1" ]] && prune_arg=(--prune)
  log "applying retention"
  if ! restic forget \
    --tag "$PRIMARY_TAG" \
    --host "$HOST_LABEL" \
    --group-by host \
    --keep-daily "$KEEP_DAILY" \
    --keep-weekly "$KEEP_WEEKLY" \
    --keep-monthly "$KEEP_MONTHLY" \
    --keep-yearly "$KEEP_YEARLY" \
    "${prune_arg[@]}" \
    >"$STATE_DIR/last-forget.out" 2>"$STATE_DIR/last-forget.err"; then
    if [[ -n "${SNAPSHOT_ID:-}" ]]; then
      FAIL_DETAIL="snapshot ${SNAPSHOT_ID} was written, but restic forget failed"
    else
      FAIL_DETAIL="restic forget failed"
    fi
    exit 1
  fi
}

cmd_init() {
  reject_extra_args "$@"
  begin_command
  if [[ "$REPOSITORY" == /* ]]; then
    mkdir -p -- "$REPOSITORY"
    chmod 700 "$REPOSITORY" || true
  fi
  if ! restic init >"$STATE_DIR/init.out" 2>"$STATE_DIR/init.err"; then
    die "restic init failed"
  fi
  NOTIFY_DONE=1
  log "repository initialized"
}

cmd_backup() {
  reject_extra_args "$@"
  local -a paths=() tags=()
  local rc=0 json err targets body
  begin_command
  acquire_lock
  ensure_repo
  run_hooks
  write_manifest
  write_exclude_file "$STATE_DIR/excludes.txt"
  collect_paths paths
  paths+=("$DUMP_DIR")
  tag_args tags
  json="$STATE_DIR/last-backup.json"
  err="$STATE_DIR/last-backup.err"
  log "starting restic backup"
  restic backup \
    --host "$HOST_LABEL" \
    --exclude-file "$STATE_DIR/excludes.txt" \
    --exclude-caches \
    --json \
    "${tags[@]}" \
    -- "${paths[@]}" >"$json" 2>"$err" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    FAIL_DETAIL="restic backup failed (exit ${rc})"
    exit 1
  fi
  IFS=$'\t' read -r SNAPSHOT_ID _added _duration < <(python3 "$HOMELAB_BACKUP_LIB/load_config.py" summary "$json") \
    || die "could not read the restic summary"
  apply_retention
  remove_dumps
  targets="$(paste -sd, "$PLAN_DIR/targets.list")"
  body="$(
    printf 'backup ok\nsnapshot: %s\nhost_label: %s\ntargets: %s\nadded_bytes: %s\nduration_s: %s\n' \
      "$SNAPSHOT_ID" "$HOST_LABEL" "$targets" "$_added" "$_duration"
  )"
  if ! notify success "$body"; then
    log "warning: backup succeeded but the success notification failed"
  fi
  NOTIFY_DONE=1
  log "backup ok snapshot ${SNAPSHOT_ID}"
}

cmd_forget() {
  reject_extra_args "$@"
  begin_command
  acquire_lock
  ensure_repo
  apply_retention
  if ! notify success $'retention applied\nhost_label: '"$HOST_LABEL"; then
    log "warning: retention succeeded but the success notification failed"
  fi
  NOTIFY_DONE=1
  log "retention applied"
}

cmd_check() {
  reject_extra_args "$@"
  local rc=0
  local -a subset=()
  begin_command
  acquire_lock
  ensure_repo
  if [[ -n "$READ_DATA_SUBSET" ]]; then
    subset=(--read-data-subset "$READ_DATA_SUBSET")
  fi
  log "starting restic check"
  restic check "${subset[@]}" >"$STATE_DIR/last-check.out" 2>"$STATE_DIR/last-check.err" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    FAIL_DETAIL="restic check failed (exit ${rc})"
    exit 1
  fi
  if ! notify success $'restic check ok\nhost_label: '"$HOST_LABEL"; then
    log "warning: restic check succeeded but the success notification failed"
  fi
  NOTIFY_DONE=1
  log "restic check ok"
}

assert_safe_target() {
  local target="$1"
  local abs home_root parent any
  [[ "$target" == /* ]] || die "restore target must be an absolute path"
  [[ "$target" != "/" ]] || die "refusing to restore onto /"
  if [[ -d "$target" ]]; then
    abs="$(readlink -f -- "$target")"
  elif [[ -e "$target" ]]; then
    die "restore target exists and is not a directory"
  else
    parent="$(dirname -- "$target")"
    [[ -d "$parent" ]] || die "restore target parent does not exist"
    abs="$(readlink -f -- "$parent")/$(basename -- "$target")"
  fi
  [[ -n "$abs" && "$abs" != "/" ]] || die "refusing to restore onto /"
  if [[ -d "$HOMELAB_ROOT" ]]; then
    home_root="$(readlink -f -- "$HOMELAB_ROOT")"
  else
    home_root="$HOMELAB_ROOT"
  fi
  case "$abs" in
    "$home_root" | "$home_root"/*)
      die "refusing to restore into homelab_root"
      ;;
  esac
  case "$abs" in
    "$STATE_DIR" | "$STATE_DIR"/* | "$STAGING_DIR" | "$STAGING_DIR"/*)
      die "refusing to restore into state or staging"
      ;;
  esac
  if [[ -d "$target" ]]; then
    any="$(find "$target" -mindepth 1 -print -quit)"
    [[ -z "$any" ]] || die "restore target is not empty"
  else
    mkdir -- "$target"
  fi
}

cmd_restore() {
  local snap_id
  parse_restore_args "$@"
  [[ -n "$RESTORE_TARGET" ]] || die "restore requires --target"
  begin_command
  assert_safe_target "$RESTORE_TARGET"
  ensure_repo
  snap_id="$(resolve_snapshot "$SNAPSHOT_PICK")"
  log "restoring ${snap_id} into ${RESTORE_TARGET}"
  if ! restic restore --target "$RESTORE_TARGET" "$snap_id" >"$STATE_DIR/last-restore.out" 2>"$STATE_DIR/last-restore.err"; then
    die "restic restore failed"
  fi
  chmod -R go-rwx "$RESTORE_TARGET" || true
  NOTIFY_DONE=1
  log "restore finished: ${RESTORE_TARGET}"
  printf 'restored %s into %s\n' "$snap_id" "$RESTORE_TARGET"
}

cmd_restore_dry_run() {
  local snap_id
  parse_restore_args "$@"
  [[ -z "$RESTORE_TARGET" ]] || die "restore-dry-run does not write files; omit --target"
  [[ "$DRILL_KEEP" == "0" ]] || die "--keep is only valid for restore-drill"
  begin_command
  ensure_repo
  snap_id="$(resolve_snapshot "$SNAPSHOT_PICK")"
  log "restore dry-run lists snapshot ${snap_id}; no files will be written"
  restic ls "$snap_id" || die "restic ls failed"
  NOTIFY_DONE=1
}

_drill_note() {
  local status="$1"
  shift
  printf '%s  %s\n' "$status" "$*"
}

cmd_restore_drill() {
  local snap_id dir failed=0 name hook dump_name found base path result hits
  parse_restore_args "$@"
  [[ -z "$RESTORE_TARGET" ]] || die "restore-drill uses a scratch directory; omit --target"
  begin_command
  ensure_repo
  snap_id="$(resolve_snapshot "$SNAPSHOT_PICK")"
  dir="$(mktemp -d "${TMPDIR:-/tmp}/homelab-backup-drill.XXXXXX")"
  chmod 700 "$dir"
  log "restore drill of ${snap_id} into ${dir}"
  if ! restic restore --target "$dir" "$snap_id" >"$STATE_DIR/last-restore.out" 2>"$STATE_DIR/last-restore.err"; then
    FAIL_DETAIL="restore drill could not extract the snapshot; scratch copy kept at ${dir}"
    exit 1
  fi
  chmod -R go-rwx "$dir" || true

  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    hook="$(<"$PLAN_DIR/targets/$name/hook")"
    hook="${hook//$'\n'/}"
    case "$hook" in
      sqlite-vacuum)
        dump_name="$(<"$PLAN_DIR/targets/$name/dump_name")"
        dump_name="${dump_name//$'\n'/}"
        found="$(find "$dir" -type f -path "*/dumps/${dump_name}" -print)"
        if [[ -z "$found" || "$(printf '%s\n' "$found" | wc -l)" -ne 1 ]]; then
          _drill_note fail "${name} dump ${dump_name} was not restored exactly once"
          failed=1
          continue
        fi
        result="$(sqlite3 "$found" "PRAGMA integrity_check;")"
        if [[ "$result" == "ok" ]]; then
          _drill_note pass "${name} sqlite integrity"
        else
          _drill_note fail "${name} sqlite integrity"
          failed=1
        fi
        ;;
      pg-dumpall)
        dump_name="$(<"$PLAN_DIR/targets/$name/dump_name")"
        dump_name="${dump_name//$'\n'/}"
        found="$(find "$dir" -type f -path "*/dumps/${dump_name}" -print)"
        if [[ -z "$found" || "$(printf '%s\n' "$found" | wc -l)" -ne 1 ]]; then
          _drill_note fail "${name} dump ${dump_name} was not restored exactly once"
          failed=1
        elif grep -q "PostgreSQL database cluster dump" "$found"; then
          _drill_note pass "${name} postgres dump header"
        else
          _drill_note fail "${name} postgres dump header"
          failed=1
        fi
        ;;
      none) ;;
      *)
        _drill_note fail "unknown hook ${hook}"
        failed=1
        ;;
    esac
    while IFS= read -r path; do
      [[ -z "$path" ]] && continue
      base="$(basename -- "$path")"
      if find "$dir" -name "$base" -print -quit | grep -q .; then
        _drill_note pass "restored ${base} for ${name}"
      else
        _drill_note fail "missing ${base} for ${name}"
        failed=1
      fi
    done <"$PLAN_DIR/targets/$name/paths"
  done <"$PLAN_DIR/targets.list"

  hits="$(
    find "$dir" -type f \( -name '.env' -o -name '.env.*' -o -name 'SECRETS.md' -o -name 'tokens.json' \) -print
  )"
  if [[ -n "$hits" ]]; then
    _drill_note fail "secret-shaped files were present in the snapshot"
    failed=1
  else
    _drill_note pass "no .env, SECRETS.md, or tokens.json in the snapshot"
  fi
  hits="$(
    find "$dir" -type f \( -path '*/thumbs/*' -o -path '*/encoded-video/*' -o -path '*/icon_cache/*' \) -print
  )"
  if [[ -n "$hits" ]]; then
    _drill_note fail "cache or thumbnail files were present in the snapshot"
    failed=1
  else
    _drill_note pass "no thumbnail, encoded-video, or icon cache files"
  fi

  if [[ "$failed" -ne 0 ]]; then
    FAIL_DETAIL="restore drill failed; scratch copy kept at ${dir}"
    exit 1
  fi
  if [[ "$DRILL_KEEP" == "1" ]]; then
    log "restore drill passed; directory kept at ${dir}"
    printf 'restore drill passed (%s)\n' "$dir"
  else
    rm -rf -- "$dir"
    log "restore drill passed; scratch directory removed"
    printf 'restore drill passed\n'
  fi
  NOTIFY_DONE=1
}

cmd_notify_test() {
  reject_extra_args "$@"
  WANT_NOTIFY_FAILURE=1
  trap on_exit EXIT
  prepare_run "$HOMELAB_BACKUP_LIB"
  [[ -n "${NTFY_URL:-}" && -n "${NTFY_TOPIC:-}" ]] || die "NTFY_URL and NTFY_TOPIC are required"
  if ! notify success "homelab-backup notify test" force; then
    die "notification failed"
  fi
  NOTIFY_DONE=1
  log "notify test sent"
}

parse_restore_args() {
  SNAPSHOT_PICK="latest"
  RESTORE_TARGET=""
  DRILL_KEEP=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --snapshot)
        [[ $# -ge 2 ]] || die "--snapshot needs a value"
        SNAPSHOT_PICK="$2"
        shift 2
        ;;
      --target)
        [[ $# -ge 2 ]] || die "--target needs a value"
        RESTORE_TARGET="$2"
        shift 2
        ;;
      --keep)
        DRILL_KEEP=1
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
}
