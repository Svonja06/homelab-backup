#!/usr/bin/env bash
# Shared helpers for homelab-backup. Sourced, not executed.
# SPDX-License-Identifier: MIT

if [[ -n "${_HOMELAB_BACKUP_COMMON:-}" ]]; then
  return 0
fi
_HOMELAB_BACKUP_COMMON=1

HOST_LABEL=""
# shellcheck disable=SC2034 # read by assert_safe_target in commands.sh; unexported so restic and sqlite do not inherit it
HOMELAB_ROOT=""
STATE_DIR=""
STAGING_DIR=""
REPOSITORY=""
# shellcheck disable=SC2034 # read by resolve_snapshot and apply_retention in commands.sh; unexported so child processes do not inherit it
PRIMARY_TAG="homelab-backup"
# shellcheck disable=SC2034 # read by apply_retention in commands.sh; unexported so child processes do not inherit it
KEEP_DAILY=""
# shellcheck disable=SC2034 # read by apply_retention in commands.sh; unexported so child processes do not inherit it
KEEP_WEEKLY=""
# shellcheck disable=SC2034 # read by apply_retention in commands.sh; unexported so child processes do not inherit it
KEEP_MONTHLY=""
# shellcheck disable=SC2034 # read by apply_retention in commands.sh; unexported so child processes do not inherit it
KEEP_YEARLY=""
# shellcheck disable=SC2034 # read by apply_retention in commands.sh; unexported so child processes do not inherit it
PRUNE=""
# shellcheck disable=SC2034 # read by cmd_check in commands.sh; unexported so child processes do not inherit it
READ_DATA_SUBSET=""
# shellcheck disable=SC2034 # read by notify() in notify.sh; unexported so curl does not inherit it
NOTIFY_ON_SUCCESS=""
# shellcheck disable=SC2034 # read by notify() in notify.sh; unexported so curl does not inherit it
NOTIFY_ON_FAILURE=""
LOG_FILE=""
PLAN_DIR=""
DUMP_DIR=""
FAIL_DETAIL=""
# shellcheck disable=SC2034 # read by on_exit in notify.sh; unexported so child processes do not inherit it
NOTIFY_DONE=0
# shellcheck disable=SC2034 # read by on_exit in notify.sh; unexported so child processes do not inherit it
WANT_NOTIFY_FAILURE=0
# shellcheck disable=SC2034 # read by cmd_backup and apply_retention in commands.sh; unexported so child processes do not inherit it
SNAPSHOT_ID=""
# shellcheck disable=SC2034 # read by the restore commands in commands.sh; unexported so child processes do not inherit it
SNAPSHOT_PICK="latest"
# shellcheck disable=SC2034 # read by the restore commands in commands.sh; unexported so child processes do not inherit it
RESTORE_TARGET=""
# shellcheck disable=SC2034 # read by the restore commands in commands.sh; unexported so child processes do not inherit it
DRILL_KEEP=0

log() {
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) $*"
  printf '%s\n' "$line" >&2
  if [[ -n "${LOG_FILE:-}" ]]; then
    printf '%s\n' "$line" >>"$LOG_FILE"
  fi
}

die() {
  FAIL_DETAIL="$*"
  log "error: ${FAIL_DETAIL}"
  exit 1
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "$cmd" >/dev/null 2>&1 || die "required command not found: $cmd"
  done
}

scrub_text() {
  local lib="$1"
  python3 "$lib/load_config.py" scrub
}

load_env_file() {
  local file="$1"
  local line key val mode
  [[ -n "$file" ]] || return 0
  [[ -f "$file" ]] || die "env file not found: $file"
  mode="$(stat -c '%a' "$file")"
  [[ "$mode" =~ 00$ ]] || die "env file must be mode 600 or stricter: $file"
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*# ]] && continue
    [[ "$line" =~ ^[[:space:]]*$ ]] && continue
    line="${line#export }"
    [[ "$line" =~ ^[A-Z][A-Z0-9_]*= ]] || die "invalid env line in $file"
    key="${line%%=*}"
    val="${line#*=}"
    if [[ "$val" == \"*\" ]]; then
      val="${val#\"}"
      val="${val%\"}"
    elif [[ "$val" == \'*\' ]]; then
      val="${val#\'}"
      val="${val%\'}"
    fi
    # Quoted on purpose: the pattern is the literal characters, not an expansion.
    # shellcheck disable=SC2016
    case "$val" in
      *'$('*|*'`'*) die "env file contains command substitution" ;;
    esac
    case "$key" in
      RESTIC_REPOSITORY) RESTIC_REPOSITORY=$val; export RESTIC_REPOSITORY ;;
      RESTIC_PASSWORD) RESTIC_PASSWORD=$val; export RESTIC_PASSWORD ;;
      RESTIC_PASSWORD_FILE) RESTIC_PASSWORD_FILE=$val; export RESTIC_PASSWORD_FILE ;;
      NTFY_URL) NTFY_URL=$val; export NTFY_URL ;;
      NTFY_TOPIC) NTFY_TOPIC=$val; export NTFY_TOPIC ;;
      NTFY_TOKEN) NTFY_TOKEN=$val; export NTFY_TOKEN ;;
      IMMICH_DB_PASSWORD) IMMICH_DB_PASSWORD=$val; export IMMICH_DB_PASSWORD ;;
      HOMELAB_BACKUP_CONFIG) HOMELAB_BACKUP_CONFIG=$val; export HOMELAB_BACKUP_CONFIG ;;
      *) die "env file key is not allowed: $key" ;;
    esac
  done <"$file"
}

resolve_config() {
  if [[ -n "${HOMELAB_BACKUP_CONFIG:-}" ]]; then
    CONFIG=$HOMELAB_BACKUP_CONFIG
  elif [[ -f /etc/homelab-backup/backup.yml ]]; then
    CONFIG=/etc/homelab-backup/backup.yml
  else
    die "no config file; copy backup.example.yml and set HOMELAB_BACKUP_CONFIG"
  fi
  [[ -f "$CONFIG" ]] || die "config file not found: $CONFIG"
}

prepare_run() {
  local lib="$1"
  require_cmd python3 stat flock
  if [[ -n "${HOMELAB_BACKUP_ENV:-}" ]]; then
    load_env_file "$HOMELAB_BACKUP_ENV"
  fi
  resolve_config
  PLAN_DIR="$(mktemp -d "${TMPDIR:-/tmp}/homelab-backup-plan.XXXXXX")"
  chmod 700 "$PLAN_DIR"
  python3 "$lib/load_config.py" plan "$CONFIG" "$PLAN_DIR" || die "config rejected"
  # shellcheck disable=SC1090,SC1091
  set -a
  # shellcheck disable=SC1090,SC1091
  . "$PLAN_DIR/meta.env"
  set +a
  [[ -n "$REPOSITORY" && -n "$STATE_DIR" && -n "$STAGING_DIR" && -n "$HOST_LABEL" ]] || die "plan was incomplete"
  export RESTIC_REPOSITORY="$REPOSITORY"
  mkdir -p -- "$STATE_DIR/cache"
  chmod 700 "$STATE_DIR" "$STATE_DIR/cache" || true
  export RESTIC_CACHE_DIR="$STATE_DIR/cache"
  LOG_FILE="$STATE_DIR/homelab-backup.log"
  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE" || true
  DUMP_DIR="${STAGING_DIR%/}/dumps"
}

require_password() {
  local mode
  if [[ -n "${RESTIC_PASSWORD_FILE:-}" ]]; then
    [[ -f "$RESTIC_PASSWORD_FILE" ]] || die "RESTIC_PASSWORD_FILE does not exist"
    mode="$(stat -c '%a' "$RESTIC_PASSWORD_FILE")"
    [[ "$mode" =~ 00$ ]] || die "RESTIC_PASSWORD_FILE must be mode 600 or stricter"
    unset RESTIC_PASSWORD
    export RESTIC_PASSWORD_FILE
    return 0
  fi
  [[ -n "${RESTIC_PASSWORD:-}" ]] || die "set RESTIC_PASSWORD or RESTIC_PASSWORD_FILE"
}

acquire_lock() {
  local lock="$STATE_DIR/run.lock"
  mkdir -p -- "$STATE_DIR"
  chmod 700 "$STATE_DIR" || true
  : >>"$lock"
  chmod 600 "$lock" || true
  exec 9>>"$lock"
  if ! flock -n 9; then
    die "another homelab-backup run holds the lock"
  fi
}

ensure_repo() {
  local err="$STATE_DIR/repo-probe.err"
  if ! restic cat config >/dev/null 2>"$err"; then
    die "restic repository is not ready; run homelab-backup init"
  fi
}

remove_dumps() {
  [[ -n "${DUMP_DIR:-}" ]] || return 0
  case "$DUMP_DIR" in
    /*/dumps) ;;
    *)
      log "warning: not removing unexpected dump path"
      return 0
      ;;
  esac
  if [[ ! -d "$DUMP_DIR" ]]; then
    return 0
  fi
  rm -rf -- "$DUMP_DIR"
}

cleanup_plan() {
  [[ -n "${PLAN_DIR:-}" && -d "$PLAN_DIR" ]] || return 0
  case "$PLAN_DIR" in
    */homelab-backup-plan.*) rm -rf -- "$PLAN_DIR" ;;
    *) log "warning: not removing unexpected plan path" ;;
  esac
}

