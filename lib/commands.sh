#!/usr/bin/env bash
# backup, retention, check, and restore commands. Sourced after the other libs.
# SPDX-License-Identifier: MIT

if [[ -z "${_HOMELAB_BACKUP_COMMON:-}" ]]; then
  # shellcheck source=lib/common.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
fi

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

# Same keep-* / tag / host selection that forget and prune-report share.
# Callers add --prune or --dry-run themselves. This helper never adds either.
retention_policy_args() {
  local -n _policy=$1
  _policy+=(
    --tag "$PRIMARY_TAG"
    --host "$HOST_LABEL"
    --group-by host
    --keep-daily "$KEEP_DAILY"
    --keep-weekly "$KEEP_WEEKLY"
    --keep-monthly "$KEEP_MONTHLY"
    --keep-yearly "$KEEP_YEARLY"
  )
}

apply_retention() {
  local -a prune_arg=() policy_args=()
  retention_policy_args policy_args
  [[ "$PRUNE" == "1" ]] && prune_arg=(--prune)
  log "applying retention"
  if ! restic forget \
    "${policy_args[@]}" \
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

parse_prune_report_args() {
  PRUNE_REPORT_FORMAT="table"
  PRUNE_REPORT_NOTIFY=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --format)
        [[ $# -ge 2 ]] || die "--format needs a value"
        PRUNE_REPORT_FORMAT="$2"
        shift 2
        ;;
      --notify)
        PRUNE_REPORT_NOTIFY=1
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
  case "$PRUNE_REPORT_FORMAT" in
    table | markdown | json) ;;
    *)
      die "--format must be table, markdown, or json"
      ;;
  esac
}

# Print a sanitized retention report. restic JSON includes hostname, username,
# and paths; the report keeps snapshot ids, times, reasons, and HOST_LABEL.
_print_prune_report() {
  local json_file="$1"
  python3 - "$json_file" "$PRUNE_REPORT_FORMAT" "$HOST_LABEL" "$PRIMARY_TAG" \
    "$KEEP_DAILY" "$KEEP_WEEKLY" "$KEEP_MONTHLY" "$KEEP_YEARLY" <<'PY'
import json
import sys

json_file, fmt, host_label, tag, keep_daily, keep_weekly, keep_monthly, keep_yearly = sys.argv[1:]
raw = open(json_file, encoding="utf-8").read().strip()
if not raw:
    groups = []
else:
    try:
        loaded = json.loads(raw)
    except json.JSONDecodeError:
        raise SystemExit(1)
    if loaded is None:
        groups = []
    elif isinstance(loaded, list):
        groups = loaded
    else:
        raise SystemExit(1)

def as_list(value):
    if value is None:
        return []
    if isinstance(value, list):
        return value
    raise SystemExit(1)

def snap_id(snap):
    value = snap.get("id")
    if isinstance(value, str) and value:
        return value
    return ""

def short_id(snap):
    value = snap.get("short_id")
    if isinstance(value, str) and value:
        return value
    sid = snap_id(snap)
    return sid[:8] if sid else ""

def snap_time(snap):
    value = snap.get("time")
    if isinstance(value, str):
        return value
    return ""

def reason_matches(item):
    matches = item.get("matches") if isinstance(item, dict) else None
    if not isinstance(matches, list):
        return []
    return [str(match) for match in matches if isinstance(match, str) and match]

keep_rows = []
remove_rows = []
for group in groups:
    if not isinstance(group, dict):
        raise SystemExit(1)
    reasons = as_list(group.get("reasons"))
    by_id = {}
    by_time = {}
    for item in reasons:
        if not isinstance(item, dict):
            raise SystemExit(1)
        snap = item.get("snapshot") if isinstance(item.get("snapshot"), dict) else {}
        matches = reason_matches(item)
        sid = snap_id(snap)
        if sid:
            by_id[sid] = matches
        stamp = snap_time(snap)
        if stamp:
            by_time[stamp] = matches
    for snap in as_list(group.get("keep")):
        if not isinstance(snap, dict):
            raise SystemExit(1)
        sid = snap_id(snap)
        stamp = snap_time(snap)
        matches = by_id.get(sid) or by_time.get(stamp) or []
        keep_rows.append(
            {
                "id": sid,
                "short_id": short_id(snap),
                "time": stamp,
                "reasons": matches,
            }
        )
    for snap in as_list(group.get("remove")):
        if not isinstance(snap, dict):
            raise SystemExit(1)
        remove_rows.append(
            {
                "id": snap_id(snap),
                "short_id": short_id(snap),
                "time": snap_time(snap),
            }
        )

policy = {
    "host_label": host_label,
    "tag": tag,
    "keep_daily": int(keep_daily),
    "keep_weekly": int(keep_weekly),
    "keep_monthly": int(keep_monthly),
    "keep_yearly": int(keep_yearly),
}
counts = {
    "keep": len(keep_rows),
    "remove": len(remove_rows),
    "total": len(keep_rows) + len(remove_rows),
}

def reasons_text(row):
    return ", ".join(row["reasons"]) if row["reasons"] else "-"

if fmt == "json":
    json.dump(
        {
            "policy": policy,
            "keep": keep_rows,
            "remove": remove_rows,
            "counts": counts,
        },
        sys.stdout,
        indent=2,
        sort_keys=True,
    )
    sys.stdout.write("\n")
elif fmt == "markdown":
    print("# Prune report")
    print()
    print("Dry run. Nothing was removed.")
    print()
    print("## Policy")
    print()
    print(f"- host_label: `{policy['host_label']}`")
    print(f"- tag: `{policy['tag']}`")
    print(f"- keep_daily: {policy['keep_daily']}")
    print(f"- keep_weekly: {policy['keep_weekly']}")
    print(f"- keep_monthly: {policy['keep_monthly']}")
    print(f"- keep_yearly: {policy['keep_yearly']}")
    print()
    print(f"## Keep ({counts['keep']})")
    print()
    if keep_rows:
        print("| ID | Time | Reasons |")
        print("| --- | --- | --- |")
        for row in keep_rows:
            reasons = reasons_text(row).replace("|", "/")
            print(f"| `{row['short_id']}` | {row['time']} | {reasons} |")
    else:
        print("None.")
    print()
    print(f"## Remove ({counts['remove']})")
    print()
    if remove_rows:
        print("| ID | Time |")
        print("| --- | --- |")
        for row in remove_rows:
            print(f"| `{row['short_id']}` | {row['time']} |")
    else:
        print("None.")
    print()
    print(
        f"Counts: keep {counts['keep']}, remove {counts['remove']}, total {counts['total']}"
    )
else:
    print("prune report (dry-run)")
    print(f"host_label: {policy['host_label']}")
    print(f"tag: {policy['tag']}")
    print(
        "policy: keep_daily={keep_daily} keep_weekly={keep_weekly} "
        "keep_monthly={keep_monthly} keep_yearly={keep_yearly}".format(**policy)
    )
    print()
    print(f"keep {counts['keep']} snapshots:")
    if keep_rows:
        print(f"{'ID':<10} {'Time':<32} Reasons")
        for row in keep_rows:
            print(f"{row['short_id']:<10} {row['time']:<32} {reasons_text(row)}")
    else:
        print("none")
    print()
    print(f"remove {counts['remove']} snapshots:")
    if remove_rows:
        print(f"{'ID':<10} Time")
        for row in remove_rows:
            print(f"{row['short_id']:<10} {row['time']}")
    else:
        print("none")
    print()
    print(
        f"counts: keep {counts['keep']}, remove {counts['remove']}, total {counts['total']}"
    )
PY
}

cmd_prune_report() {
  local json err rc=0 arg
  local -a policy_args=() forget_cmd=()
  parse_prune_report_args "$@"
  begin_command
  ensure_repo
  retention_policy_args policy_args
  forget_cmd=(restic forget --dry-run --json "${policy_args[@]}")
  for arg in "${forget_cmd[@]}"; do
    [[ "$arg" != "--prune" ]] || die "prune-report refuses --prune"
  done
  json="$STATE_DIR/last-prune-report.json"
  err="$STATE_DIR/last-prune-report.err"
  log "prune report dry-run; repository will not be changed"
  "${forget_cmd[@]}" >"$json" 2>"$err" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    die "restic forget --dry-run failed (exit ${rc})"
  fi
  if ! report="$(_print_prune_report "$json")"; then
    die "could not read restic forget dry-run output"
  fi
  printf '%s\n' "$report"
  if [[ "$PRUNE_REPORT_NOTIFY" == "1" ]]; then
    if ! notify success "$report"; then
      log "warning: prune report succeeded but the success notification failed"
    fi
  fi
  NOTIFY_DONE=1
  log "prune report finished"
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

_verify_on_exit() {
  local rc=$?
  set +e
  if [[ "$rc" -eq 0 && "${VERIFY_KEEP:-0}" != "1" && -n "${VERIFY_DIR:-}" ]]; then
    rm -rf -- "$VERIFY_DIR"
  fi
  on_exit "$rc"
}

# Escape glob metacharacters so restic --include matches this path only.
_verify_pattern() {
  local path="$1"
  path="${path//\[/[[]}"
  path="${path//\*/[*]}"
  path="${path//\?/[?]}"
  printf '%s' "$path"
}

_is_staging_dump() {
  local path="$1"
  local root="${DUMP_DIR%/}"
  [[ -n "$root" && "$root" == /* ]] || return 1
  [[ "$path" == "$root" || "$path" == "$root"/* ]]
}

_sha256_file() {
  local line
  line="$(sha256sum -- "$1")" || return 1
  printf '%s' "${line%% *}"
}

_sha256_dump() {
  local line snap_id="$1" path="$2"
  line="$(restic dump "$snap_id" "$path" 2>"$STATE_DIR/verify-dump.err" | sha256sum)" || return 1
  printf '%s' "${line%% *}"
}

_valid_sha256() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]]
}

# Evenly spaced paths from the sorted list, always including the ends when
# the snapshot has more regular files than the sample size.
_verify_pick_samples() {
  local snap_id="$1"
  local dest="$2"
  local restic_rc python_rc
  local -a pipe_rc=()
  set +e
  restic ls --json "$snap_id" 2>"$STATE_DIR/verify-ls.err" | python3 -c '
import json
import sys

count = int(sys.argv[1])
files = []
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    try:
        node = json.loads(line)
    except json.JSONDecodeError:
        raise SystemExit(1)
    if node.get("struct_type") != "node" or node.get("type") != "file":
        continue
    path = node.get("path")
    if not isinstance(path, str) or not path.startswith("/") or "\n" in path:
        raise SystemExit(1)
    files.append(path)

files = sorted(set(files))
if not files:
    raise SystemExit(2)
if len(files) > count:
    if count == 1:
        files = [files[0]]
    else:
        span = len(files) - 1
        chosen = []
        last = None
        for index in range(count):
            idx = (index * span) // (count - 1)
            if idx != last:
                chosen.append(files[idx])
                last = idx
        files = chosen
for path in files:
    sys.stdout.write(path + "\n")
' "$VERIFY_SAMPLE" >"$dest"
  pipe_rc=("${PIPESTATUS[@]}")
  set -e
  restic_rc="${pipe_rc[0]:-1}"
  python_rc="${pipe_rc[1]:-1}"
  if [[ "$restic_rc" -ne 0 || "$python_rc" -eq 1 ]]; then
    die "could not list files in snapshot ${snap_id}"
  fi
  if [[ "$python_rc" -ne 0 || ! -s "$dest" ]]; then
    die "snapshot ${snap_id} has no regular files to sample"
  fi
}

cmd_verify() {
  local snap_id dir count failed=0 path restored actual expected label
  local subset_value sample_file rc=0
  local -a subset=() restore_cmd=() sample_paths=()
  parse_verify_args "$@"
  VERIFY_DIR=""
  begin_command
  trap _verify_on_exit EXIT
  require_cmd sha256sum
  acquire_lock
  ensure_repo

  subset_value="$READ_DATA_SUBSET"
  if [[ "$VERIFY_SUBSET_OVERRIDE" == "1" ]]; then
    subset_value="$VERIFY_SUBSET"
  fi
  if [[ -n "$subset_value" ]]; then
    subset=(--read-data-subset "$subset_value")
  fi
  log "starting restic check"
  restic check "${subset[@]}" >"$STATE_DIR/last-check.out" 2>"$STATE_DIR/last-check.err" || rc=$?
  if [[ "$rc" -ne 0 ]]; then
    die "restic check failed (exit ${rc})"
  fi
  _drill_note pass "restic check"

  snap_id="$(resolve_snapshot "$SNAPSHOT_PICK")"
  sample_file="$STATE_DIR/verify-samples.txt"
  _verify_pick_samples "$snap_id" "$sample_file"
  mapfile -t sample_paths <"$sample_file"
  count="${#sample_paths[@]}"
  [[ "$count" -ge 1 ]] || die "snapshot ${snap_id} has no regular files to sample"

  dir="$(mktemp -d "${TMPDIR:-/tmp}/homelab-backup-verify.XXXXXX")"
  VERIFY_DIR="$dir"
  chmod 700 "$dir"
  log "verify snapshot ${snap_id}: restoring ${count} sample files into ${dir}"

  restore_cmd=(restic restore --target "$dir")
  for path in "${sample_paths[@]}"; do
    [[ -n "$path" ]] || continue
    restore_cmd+=(--include "$(_verify_pattern "$path")")
  done
  restore_cmd+=("$snap_id")
  if ! "${restore_cmd[@]}" >"$STATE_DIR/last-verify.out" 2>"$STATE_DIR/last-verify.err"; then
    FAIL_DETAIL="verify could not restore sample files; scratch copy kept at ${dir}"
    log "$FAIL_DETAIL"
    printf '%s\n' "$FAIL_DETAIL"
    exit 1
  fi
  chmod -R go-rwx "$dir" || true

  for path in "${sample_paths[@]}"; do
    [[ -n "$path" ]] || continue
    restored="${dir%/}${path}"
    if [[ ! -f "$restored" ]]; then
      _drill_note fail "missing restored file ${path}"
      failed=1
      continue
    fi
    if ! actual="$(_sha256_file "$restored")" || ! _valid_sha256 "$actual"; then
      _drill_note fail "could not hash restored file ${path}"
      failed=1
      continue
    fi
    # A staging dump is removed after a successful backup, and a later dump
    # on disk is a different file. Hash the snapshot bytes instead. Do the
    # same when the path is absent, which is the case on a fresh host.
    if [[ -f "$path" ]] && ! _is_staging_dump "$path"; then
      label="live"
      if ! expected="$(_sha256_file "$path")" || ! _valid_sha256 "$expected"; then
        _drill_note fail "could not hash live file ${path}"
        failed=1
        continue
      fi
    else
      label="repository"
      if ! expected="$(_sha256_dump "$snap_id" "$path")" || ! _valid_sha256 "$expected"; then
        _drill_note fail "could not hash repository copy ${path}"
        failed=1
        continue
      fi
    fi
    if [[ "$actual" == "$expected" ]]; then
      _drill_note pass "sha256 ${path} (${label})"
    else
      _drill_note fail "sha256 mismatch ${path} (${label})"
      failed=1
    fi
  done

  if [[ "$failed" -ne 0 ]]; then
    FAIL_DETAIL="verify failed; scratch copy kept at ${dir}"
    log "$FAIL_DETAIL"
    printf '%s\n' "$FAIL_DETAIL"
    exit 1
  fi
  if [[ "$VERIFY_KEEP" == "1" ]]; then
    log "verify passed; directory kept at ${dir}"
    printf 'verify passed (%s)\n' "$dir"
  else
    log "verify passed"
    printf 'verify passed\n'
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

parse_verify_args() {
  SNAPSHOT_PICK="latest"
  VERIFY_SAMPLE=5
  VERIFY_KEEP=0
  VERIFY_SUBSET=""
  VERIFY_SUBSET_OVERRIDE=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --snapshot)
        [[ $# -ge 2 ]] || die "--snapshot needs a value"
        SNAPSHOT_PICK="$2"
        shift 2
        ;;
      --sample)
        [[ $# -ge 2 ]] || die "--sample needs a value"
        VERIFY_SAMPLE="$2"
        shift 2
        ;;
      --read-data-subset)
        [[ $# -ge 2 ]] || die "--read-data-subset needs a value"
        VERIFY_SUBSET="$2"
        VERIFY_SUBSET_OVERRIDE=1
        shift 2
        ;;
      --keep)
        VERIFY_KEEP=1
        shift
        ;;
      *)
        die "unknown argument: $1"
        ;;
    esac
  done
  [[ "$VERIFY_SAMPLE" =~ ^[1-9][0-9]{0,5}$ ]] || die "--sample must be a positive integer"
  if [[ "$VERIFY_SUBSET_OVERRIDE" == "1" ]]; then
    [[ "$VERIFY_SUBSET" =~ ^([0-9]+(\.[0-9]+)?%|[0-9]+/[0-9]+|[0-9]+[kKmMgGtT])$ ]] \
      || die "--read-data-subset must look like 5%, 1/10, or 10M"
  fi
}
