#!/usr/bin/env bash
# ntfy notifications. Sourced after common.sh.
# SPDX-License-Identifier: MIT

if [[ -n "${_HOMELAB_BACKUP_NOTIFY:-}" ]]; then
  return 0
fi

if [[ -z "${_HOMELAB_BACKUP_COMMON:-}" ]]; then
  # shellcheck source=lib/common.sh
  . "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
fi

_HOMELAB_BACKUP_NOTIFY=1

notify() {
  local kind="$1"
  local body="$2"
  local force="${3:-}"
  local title priority tags url base
  local -a curl_args

  if [[ "$force" != "force" ]]; then
    if [[ "$kind" == "success" && "${NOTIFY_ON_SUCCESS:-1}" != "1" ]]; then
      return 0
    fi
    if [[ "$kind" == "failure" && "${NOTIFY_ON_FAILURE:-1}" != "1" ]]; then
      return 0
    fi
  fi

  if [[ -z "${NTFY_URL:-}" || -z "${NTFY_TOPIC:-}" ]]; then
    log "notification skipped (NTFY_URL or NTFY_TOPIC unset)"
    return 0
  fi

  if [[ ! "$NTFY_URL" =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?$ ]]; then
    log "notification skipped (NTFY_URL is not a plain http(s) URL)"
    return 1
  fi
  if [[ ! "$NTFY_TOPIC" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
    log "notification skipped (NTFY_TOPIC must be a short token)"
    return 1
  fi

  if [[ "$kind" == "success" ]]; then
    title="homelab-backup ok"
    priority="low"
    tags="white_check_mark"
  else
    title="homelab-backup failed"
    priority="high"
    tags="warning"
  fi

  base="${NTFY_URL%/}"
  url="${base}/${NTFY_TOPIC}"
  curl_args=(
    --silent
    --show-error
    --fail
    --max-time 20
    -H "Title: ${title}"
    -H "Priority: ${priority}"
    -H "Tags: ${tags}"
    --data-binary @-
  )
  if [[ -n "${NTFY_TOKEN:-}" ]]; then
    curl_args+=(-H "Authorization: Bearer ${NTFY_TOKEN}")
  fi
  curl_args+=("$url")

  log "sending ${kind} notification"
  # Body is piped so it does not appear in the process list.
  printf '%s' "$body" | curl "${curl_args[@]}" >/dev/null
}

on_exit() {
  local rc=$?
  local detail lib
  set +e
  remove_dumps
  if [[ "$rc" -ne 0 && "${WANT_NOTIFY_FAILURE:-0}" == 1 && "${NOTIFY_DONE:-0}" == 0 ]]; then
    NOTIFY_DONE=1
    lib="${HOMELAB_BACKUP_LIB:-}"
    detail="${FAIL_DETAIL:-command failed}"
    if [[ -n "$lib" ]]; then
      detail="$(printf '%s' "$detail" | scrub_text "$lib")"
    fi
    notify failure "${detail:-command failed}" || log "warning: failure notification was not delivered"
  fi
  cleanup_plan
  exit "$rc"
}
