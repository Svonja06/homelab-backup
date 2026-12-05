#!/usr/bin/env bash
# Consistent dumps taken before restic reads files. Sourced after common.sh.
# SPDX-License-Identifier: MIT

if [[ -z "${_HOMELAB_BACKUP_COMMON:-}" ]]; then
  # shellcheck source=lib/common.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
fi

_trim_file() {
  local value
  value="$(<"$1")"
  printf '%s' "$value"
}

run_sqlite_vacuum() {
  local target="$1"
  local src="$2"
  local dest="$3"
  local result
  require_cmd sqlite3
  [[ "$src" != *"'"* && "$dest" != *"'"* ]] || die "sqlite path contains a quote"
  [[ "$src" != "$dest" ]] || die "sqlite dump destination must differ from the source"
  [[ -f "$src" ]] || die "sqlite database not found for ${target}: ${src}"
  [[ ! -d "$dest" ]] || die "sqlite dump destination is a directory"
  mkdir -p -- "$(dirname -- "$dest")"
  rm -f -- "$dest"
  log "sqlite VACUUM INTO for ${target}"
  if ! sqlite3 "$src" "VACUUM INTO '${dest}'"; then
    rm -f -- "$dest"
    die "sqlite VACUUM INTO failed for ${target}"
  fi
  result="$(sqlite3 "$dest" "PRAGMA integrity_check;")"
  [[ "$result" == "ok" ]] || die "sqlite integrity check failed for ${target}"
  chmod 600 "$dest" || true
}

run_pg_dumpall() {
  local target="$1"
  local container="$2"
  local db_user="$3"
  local dest="$4"
  local -a cmd
  require_cmd docker timeout
  [[ "$container" =~ ^[A-Za-z0-9][A-Za-z0-9_.-]*$ ]] || die "unsafe container name for ${target}"
  [[ "$db_user" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "unsafe database user for ${target}"
  mkdir -p -- "$(dirname -- "$dest")"
  rm -f -- "$dest"
  cmd=(docker exec)
  if [[ -n "${IMMICH_DB_PASSWORD:-}" ]]; then
    cmd+=(-e "PGPASSWORD=${IMMICH_DB_PASSWORD}")
  fi
  cmd+=(-- "$container" pg_dumpall --clean --if-exists --username="$db_user" --no-password)
  log "pg_dumpall for ${target} from container ${container}"
  if ! timeout 30m "${cmd[@]}" >"$dest"; then
    rm -f -- "$dest"
    die "pg_dumpall failed for ${target}"
  fi
  if ! grep -q "PostgreSQL database cluster dump" "$dest"; then
    rm -f -- "$dest"
    die "pg_dumpall output for ${target} is missing the expected header"
  fi
  chmod 600 "$dest" || true
}

run_hooks() {
  local name hook src dest container db_user dump_name
  mkdir -p -- "$DUMP_DIR"
  chmod 700 "$DUMP_DIR"
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    hook="$(_trim_file "$PLAN_DIR/targets/$name/hook")"
    case "$hook" in
      none) ;;
      sqlite-vacuum)
        src="$(_trim_file "$PLAN_DIR/targets/$name/sqlite_file")"
        dump_name="$(_trim_file "$PLAN_DIR/targets/$name/dump_name")"
        dest="$DUMP_DIR/$dump_name"
        run_sqlite_vacuum "$name" "$src" "$dest"
        ;;
      pg-dumpall)
        container="$(_trim_file "$PLAN_DIR/targets/$name/container")"
        db_user="$(_trim_file "$PLAN_DIR/targets/$name/database_user")"
        dump_name="$(_trim_file "$PLAN_DIR/targets/$name/dump_name")"
        dest="$DUMP_DIR/$dump_name"
        run_pg_dumpall "$name" "$container" "$db_user" "$dest"
        ;;
      *)
        die "unknown hook for ${name}: ${hook}"
        ;;
    esac
  done <"$PLAN_DIR/targets.list"
}

write_manifest() {
  local name hook manifest="$DUMP_DIR/MANIFEST.txt"
  {
    printf 'homelab-backup %s\n' "$VERSION"
    printf 'host_label=%s\n' "$HOST_LABEL"
    while IFS= read -r name; do
      [[ -z "$name" ]] && continue
      hook="$(_trim_file "$PLAN_DIR/targets/$name/hook")"
      printf 'target %s hook=%s\n' "$name" "$hook"
    done <"$PLAN_DIR/targets.list"
  } >"$manifest"
  chmod 600 "$manifest" || true
}

collect_paths() {
  local -n _paths=$1
  local name path
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    while IFS= read -r path; do
      [[ -z "$path" ]] && continue
      if [[ ! -e "$path" ]]; then
        die "missing path for ${name}: ${path}"
      fi
      _paths+=("$path")
    done <"$PLAN_DIR/targets/$name/paths"
  done <"$PLAN_DIR/targets.list"
}

write_exclude_file() {
  local dest="$1"
  local name
  : >"$dest"
  cat "$PLAN_DIR/global-excludes" >>"$dest"
  while IFS= read -r name; do
    [[ -z "$name" ]] && continue
    if [[ -s "$PLAN_DIR/targets/$name/excludes" ]]; then
      cat "$PLAN_DIR/targets/$name/excludes" >>"$dest"
    fi
  done <"$PLAN_DIR/targets.list"
  chmod 600 "$dest" || true
}

tag_args() {
  local -n _args=$1
  local tag
  while IFS= read -r tag; do
    [[ -z "$tag" ]] && continue
    _args+=(--tag "$tag")
  done <"$PLAN_DIR/tags"
}
