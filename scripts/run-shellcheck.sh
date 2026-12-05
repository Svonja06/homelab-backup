#!/usr/bin/env bash
# Lint every shell script from the entrypoints that source it.
# -x follows the source directives. -a reports findings inside sourced files.
# Passing a library as its own root hides reads in the other files that
# entrypoint sources, which is what SC2034 was flagging.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"

is_shell_shebang() {
  local line
  IFS= read -r line <"$1" || return 1
  [[ "$line" == "#!"* ]] || return 1
  # Word boundaries so "bash" is not also matched as "sh".
  [[ "$line" =~ (^|[^[:alnum:]_])(bash|dash|ksh|sh)([^[:alnum:]_]|$) ]]
}

files=()
while IFS= read -r -d '' path; do
  files+=("${path#./}")
done < <(find . -path './.git' -prune -o -type f -name '*.sh' -print0 | sort -z)

while IFS= read -r -d '' path; do
  base="${path##*/}"
  if [[ "$base" == *.* ]]; then
    continue
  fi
  if is_shell_shebang "$path"; then
    files+=("${path#./}")
  fi
done < <(find . -path './.git' -prune -o -type f -print0 | sort -z)

if [[ "${#files[@]}" -eq 0 ]]; then
  printf 'error: no shell scripts found\n' >&2
  exit 1
fi

declare -A sources_of=()
declare -A is_target=()

resolve_source() {
  local origin="$1"
  local spec="$2"
  local rel
  spec="${spec#\"}"
  spec="${spec%\"}"
  spec="${spec#\'}"
  spec="${spec%\'}"
  if [[ -f "$spec" ]]; then
    printf '%s\n' "${spec#./}"
    return 0
  fi
  rel="$(dirname "$origin")/$spec"
  if [[ -f "$rel" ]]; then
    printf '%s\n' "${rel#./}"
    return 0
  fi
  return 1
}

for file in "${files[@]}"; do
  sources_of["$file"]=""
  while IFS= read -r spec; do
    [[ -z "$spec" ]] && continue
    if target="$(resolve_source "$file" "$spec")"; then
      sources_of["$file"]+="${target}"$'\n'
      is_target["$target"]=1
    fi
  done < <(grep -oE 'shellcheck source=[^[:space:]]+' "$file" | sed 's/^shellcheck source=//' || true)
done

roots=()
for file in "${files[@]}"; do
  if [[ -z "${is_target[$file]:-}" ]]; then
    roots+=("$file")
  fi
done

if [[ "${#roots[@]}" -eq 0 ]]; then
  printf 'error: no shellcheck entrypoints found\n' >&2
  exit 1
fi

mapfile -t roots < <(printf '%s\n' "${roots[@]}" | sort)

declare -A seen=()
walk() {
  local file="$1"
  local child
  if [[ -n "${seen[$file]:-}" ]]; then
    return 0
  fi
  seen["$file"]=1
  while IFS= read -r child; do
    [[ -z "$child" ]] && continue
    walk "$child"
  done <<< "${sources_of[$file]:-}"
}

for file in "${roots[@]}"; do
  walk "$file"
done

missing=0
for file in "${files[@]}"; do
  if [[ -z "${seen[$file]:-}" ]]; then
    printf 'error: %s is not reached from a shellcheck entrypoint\n' "$file" >&2
    missing=1
  fi
done
if [[ "$missing" -ne 0 ]]; then
  exit 1
fi

printf 'shellcheck -x -a --shell=bash'
printf ' %q' "${roots[@]}"
printf '\n'
shellcheck -x -a --shell=bash "${roots[@]}"
