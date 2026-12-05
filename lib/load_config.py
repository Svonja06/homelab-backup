#!/usr/bin/env python3
"""Load and validate homelab-backup configuration.

Secrets stay in the environment. This module never reads RESTIC_PASSWORD.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import sys
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover - exercised only on a bare system
    print("error: python3-yaml is required (PyYAML).", file=sys.stderr)
    sys.exit(2)

VERSION = "0.1.0"

TOP_KEYS = {
    "homelab_root",
    "host_label",
    "staging_dir",
    "state_dir",
    "restic",
    "retention",
    "check",
    "notify",
    "global_excludes",
    "targets",
}
RESTIC_KEYS = {"repository", "tags"}
RETENTION_KEYS = {
    "keep_daily",
    "keep_weekly",
    "keep_monthly",
    "keep_yearly",
    "prune",
}
CHECK_KEYS = {"read_data_subset"}
NOTIFY_KEYS = {"on_success", "on_failure"}
TARGET_KEYS = {
    "name",
    "enabled",
    "hook",
    "sqlite_file",
    "dump_name",
    "container",
    "database_user",
    "paths",
    "excludes",
}
FORBIDDEN_KEYS = {
    "password",
    "passwd",
    "token",
    "secret",
    "api_key",
    "apikey",
    "restic_password",
    "ntfy_token",
    "access_key",
    "secret_key",
}
HOOKS = {"none", "sqlite-vacuum", "pg-dumpall"}
NAME_RE = re.compile(r"^[a-z][a-z0-9-]{0,40}$")
CONTAINER_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]{0,120}$")
USER_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]{0,62}$")
DUMP_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,80}$")
TAG_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,64}$")
HOST_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")
SUBSET_RE = re.compile(r"^(?:(?:\d+(?:\.\d+)?%)|(?:\d+/\d+))$")
PRIMARY_TAG = "homelab-backup"

# Applied even when the config lists its own excludes, so a typo cannot
# start shipping env files or TLS material.
FORCED_EXCLUDES = (
    "**/.env",
    "**/.env.*",
    "**/SECRETS.md",
    "**/certs/**",
    "**/certificates/**",
    "**/tokens.json",
    "**/*.key",
    "**/*id_rsa*",
    "**/*id_ed25519*",
)

RAW_SECRET_RES = (
    re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
    re.compile(r"\bghp_[A-Za-z0-9]{20,}\b"),
    re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}\b"),
)


class ConfigError(ValueError):
    """The configuration is present but not usable."""


def scrub(text: str) -> str:
    """Redact credentials before a line is logged or sent to ntfy."""
    text = re.sub(
        r"(?i)(authorization:\s*bearer\s+)\S+",
        r"\1[redacted]",
        text,
    )
    text = re.sub(
        r"(?i)([A-Za-z0-9_]*(?:password|token|secret|passwd))\s*[:=]\s*\S+",
        r"\1=[redacted]",
        text,
    )
    text = re.sub(r"://[^/\s:@]+:[^/\s@]+@", "://[redacted]@", text)
    text = text.replace("\r", " ")
    return text[:3500]


def _scan_raw(text: str) -> None:
    for pattern in RAW_SECRET_RES:
        if pattern.search(text):
            raise ConfigError("config contains a secret-shaped value; refuse to load it")
    if re.search(r"://[^/\s]*:[^/\s@]*@", text):
        raise ConfigError("config contains a URL with embedded credentials")


def _walk_forbidden(node: object, path: str = "$") -> None:
    if isinstance(node, dict):
        for key, value in node.items():
            here = f"{path}.{key}"
            if str(key).lower() in FORBIDDEN_KEYS and value not in (None, ""):
                raise ConfigError(
                    f"put secrets in the environment file, not in config ({here})"
                )
            _walk_forbidden(value, here)
    elif isinstance(node, list):
        for index, item in enumerate(node):
            _walk_forbidden(item, f"{path}[{index}]")


def _require_mapping(value: object, what: str) -> dict:
    if not isinstance(value, dict):
        raise ConfigError(f"{what} must be a mapping")
    return value


def _unknown(keys: set[str], allowed: set[str], what: str) -> None:
    extra = sorted(keys - allowed)
    if extra:
        raise ConfigError(f"unknown {what}: {', '.join(extra)}")


def _as_bool(value: object, what: str) -> bool:
    if not isinstance(value, bool):
        raise ConfigError(f"{what} must be true or false")
    return value


def _as_keep(value: object, what: str) -> int:
    if isinstance(value, bool) or not isinstance(value, int):
        raise ConfigError(f"{what} must be a positive integer")
    if value < 1 or value > 10000:
        raise ConfigError(f"{what} must be between 1 and 10000")
    return value


def _substitute(value: str, homelab_root: str) -> str:
    if "{homelab_root}" in homelab_root:
        raise ConfigError("homelab_root must not contain {homelab_root}")
    return value.replace("{homelab_root}", homelab_root)


def _check_path(value: str, what: str) -> str:
    if not isinstance(value, str) or not value:
        raise ConfigError(f"{what} must be a path")
    if any(char in value for char in "\n\r\t\0'`$"):
        raise ConfigError(f"{what} contains an unsupported character")
    if "'" in value or '"' in value:
        raise ConfigError(f"{what} must not contain quotes")
    if not value.startswith("/"):
        raise ConfigError(f"{what} must be an absolute path")
    if value.startswith("-"):
        raise ConfigError(f"{what} must not look like a flag")
    parts = Path(value).parts
    if ".." in parts:
        raise ConfigError(f"{what} must not contain ..")
    return value


def _check_pattern(value: str, what: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ConfigError(f"{what} must be a restic exclude pattern")
    if any(char in value for char in "\n\r\t\0'`$"):
        raise ConfigError(f"{what} contains an unsupported character")
    if value.startswith("-"):
        raise ConfigError(f"{what} must not look like a flag")
    return value


def _dedicated_dir(path: str, what: str) -> None:
    parts = Path(path).parts
    # ('/', 'var', 'lib', 'homelab-backup') is the shortest directory we accept.
    if len(parts) < 4 or path in {"/", "/tmp", "/var", "/opt", "/home", "/etc"}:
        raise ConfigError(f"{what} must be a dedicated directory, not a top-level path")


def _overlaps(left: str, right: str) -> bool:
    left_path = Path(left)
    right_path = Path(right)
    try:
        left_path.relative_to(right_path)
        return True
    except ValueError:
        pass
    try:
        right_path.relative_to(left_path)
        return True
    except ValueError:
        return False


def _check_repository(repository: str) -> str:
    if not isinstance(repository, str) or not repository.strip():
        raise ConfigError("set RESTIC_REPOSITORY or restic.repository")
    repository = repository.strip()
    if any(char in repository for char in "\n\r\t\0'`$"):
        raise ConfigError("repository contains an unsupported character")
    if re.search(r"://[^/\s]*:[^/\s@]*@", repository):
        raise ConfigError("repository URL must not embed credentials")
    if re.search(r"(?i)\bsftp:[^:@\s]+:[^@\s]+@", repository):
        raise ConfigError("repository URL must not embed credentials")
    return repository


def load_plan(config_path: Path) -> dict:
    """Return the normalized plan. Raises ConfigError on bad input."""
    text = config_path.read_text(encoding="utf-8")
    _scan_raw(text)
    try:
        loaded = yaml.safe_load(text)
    except yaml.YAMLError as exc:
        raise ConfigError(f"invalid YAML: {exc}") from exc
    if loaded is None:
        raise ConfigError("config is empty")
    data = _require_mapping(loaded, "config")
    _unknown(set(data), TOP_KEYS, "config keys")
    _walk_forbidden(data)

    homelab_value = str(data.get("homelab_root", "/opt/homelab"))
    if "{homelab_root}" in homelab_value:
        raise ConfigError("homelab_root must not contain {homelab_root}")
    homelab_root = _check_path(homelab_value, "homelab_root")

    host_label = str(data.get("host_label", "homelab"))
    if not HOST_RE.fullmatch(host_label):
        raise ConfigError("host_label must be a short token, not a command or hostname flag")

    state_dir = _check_path(
        _substitute(str(data.get("state_dir", "/var/lib/homelab-backup")), homelab_root),
        "state_dir",
    )
    staging_default = str(Path(state_dir) / "staging")
    staging_dir = _check_path(
        _substitute(str(data.get("staging_dir", staging_default)), homelab_root),
        "staging_dir",
    )
    _dedicated_dir(state_dir, "state_dir")
    _dedicated_dir(staging_dir, "staging_dir")
    if _overlaps(staging_dir, homelab_root) or _overlaps(state_dir, homelab_root):
        raise ConfigError("state_dir and staging_dir must sit outside homelab_root")

    restic_cfg = _require_mapping(data.get("restic", {}), "restic")
    _unknown(set(restic_cfg), RESTIC_KEYS, "restic keys")
    repository = os.environ.get("RESTIC_REPOSITORY", "").strip()
    if not repository:
        repository = str(restic_cfg.get("repository") or "").strip()
    repository = _check_repository(repository)
    if repository.startswith("/"):
        repository = _check_path(repository, "restic.repository")
        # The repository may live beside the staging directory (for example
        # under state_dir/repo). It must not sit inside a tree restic will read.
        if _overlaps(repository, homelab_root) or _overlaps(repository, staging_dir):
            raise ConfigError("restic repository must not overlap homelab_root or staging_dir")

    tags_value = restic_cfg.get("tags", [PRIMARY_TAG])
    if not isinstance(tags_value, list) or not tags_value:
        raise ConfigError("restic.tags must be a non-empty list")
    tags: list[str] = []
    for tag in tags_value:
        if not isinstance(tag, str) or not TAG_RE.fullmatch(tag):
            raise ConfigError(f"invalid restic tag: {tag!r}")
        if tag not in tags:
            tags.append(tag)
    if PRIMARY_TAG not in tags:
        tags.insert(0, PRIMARY_TAG)

    retention_cfg = _require_mapping(
        data.get(
            "retention",
            {
                "keep_daily": 7,
                "keep_weekly": 4,
                "keep_monthly": 6,
                "keep_yearly": 1,
                "prune": True,
            },
        ),
        "retention",
    )
    _unknown(set(retention_cfg), RETENTION_KEYS, "retention keys")
    retention = {
        "keep_daily": _as_keep(retention_cfg.get("keep_daily", 7), "keep_daily"),
        "keep_weekly": _as_keep(retention_cfg.get("keep_weekly", 4), "keep_weekly"),
        "keep_monthly": _as_keep(retention_cfg.get("keep_monthly", 6), "keep_monthly"),
        "keep_yearly": _as_keep(retention_cfg.get("keep_yearly", 1), "keep_yearly"),
        "prune": _as_bool(retention_cfg.get("prune", True), "prune"),
    }

    check_cfg = _require_mapping(data.get("check", {}), "check")
    _unknown(set(check_cfg), CHECK_KEYS, "check keys")
    subset = str(check_cfg.get("read_data_subset", "5%"))
    if subset and not SUBSET_RE.fullmatch(subset):
        raise ConfigError("check.read_data_subset must look like 5% or 1/10")

    notify_cfg = _require_mapping(data.get("notify", {}), "notify")
    _unknown(set(notify_cfg), NOTIFY_KEYS, "notify keys")
    notify = {
        "on_success": _as_bool(notify_cfg.get("on_success", True), "notify.on_success"),
        "on_failure": _as_bool(notify_cfg.get("on_failure", True), "notify.on_failure"),
    }

    global_excludes = _string_list(data.get("global_excludes", []), "global_excludes")
    global_excludes = [_check_pattern(_substitute(item, homelab_root), "exclude") for item in global_excludes]
    for forced in FORCED_EXCLUDES:
        if forced not in global_excludes:
            global_excludes.append(forced)

    targets_value = data.get("targets")
    if not isinstance(targets_value, list) or not targets_value:
        raise ConfigError("targets must be a non-empty list")

    targets: list[dict] = []
    names: set[str] = set()
    dump_names: set[str] = set()
    for raw_target in targets_value:
        target = _normalize_target(raw_target, homelab_root)
        if target["name"] in names:
            raise ConfigError(f"duplicate target name: {target['name']}")
        names.add(target["name"])
        if target["dump_name"]:
            if target["dump_name"] in dump_names:
                raise ConfigError(f"duplicate dump_name: {target['dump_name']}")
            dump_names.add(target["dump_name"])
        if target["enabled"]:
            for path in target["paths"]:
                if _overlaps(path, staging_dir) or _overlaps(path, state_dir):
                    raise ConfigError(f"target {target['name']} overlaps staging or state")
                if repository.startswith("/") and _overlaps(path, repository):
                    raise ConfigError(f"target {target['name']} overlaps the restic repository")
        targets.append(target)

    enabled = [target for target in targets if target["enabled"]]
    if not enabled:
        raise ConfigError("at least one target must be enabled")

    return {
        "version": VERSION,
        "homelab_root": homelab_root,
        "host_label": host_label,
        "state_dir": state_dir,
        "staging_dir": staging_dir,
        "repository": repository,
        "tags": tags,
        "primary_tag": PRIMARY_TAG,
        "retention": retention,
        "check": {"read_data_subset": subset},
        "notify": notify,
        "global_excludes": global_excludes,
        "targets": enabled,
    }


def _string_list(value: object, what: str) -> list[str]:
    if value is None:
        return []
    if not isinstance(value, list) or any(not isinstance(item, str) for item in value):
        raise ConfigError(f"{what} must be a list of strings")
    return list(value)


def _normalize_target(raw: object, homelab_root: str) -> dict:
    target = _require_mapping(raw, "target")
    _unknown(set(target), TARGET_KEYS, "target keys")
    _walk_forbidden(target)
    name = target.get("name")
    if not isinstance(name, str) or not NAME_RE.fullmatch(name):
        raise ConfigError(f"target name must match {NAME_RE.pattern}")
    enabled = _as_bool(target.get("enabled", True), f"{name}.enabled")
    hook = target.get("hook", "none")
    if hook not in HOOKS:
        raise ConfigError(f"{name}.hook must be one of: {', '.join(sorted(HOOKS))}")
    paths = [
        _check_path(_substitute(path, homelab_root), f"{name} path")
        for path in _string_list(target.get("paths", []), f"{name}.paths")
    ]
    excludes = [
        _check_pattern(_substitute(pattern, homelab_root), f"{name} exclude")
        for pattern in _string_list(target.get("excludes", []), f"{name}.excludes")
    ]
    sqlite_file = ""
    dump_name = ""
    container = ""
    database_user = ""
    if hook == "sqlite-vacuum":
        sqlite_file = _check_path(
            _substitute(str(target.get("sqlite_file", "")), homelab_root),
            f"{name}.sqlite_file",
        )
        dump_name = _dump_name(target.get("dump_name"), name)
    elif hook == "pg-dumpall":
        container = str(target.get("container", ""))
        database_user = str(target.get("database_user", ""))
        if not CONTAINER_RE.fullmatch(container):
            raise ConfigError(f"{name}.container is not a safe container name")
        if not USER_RE.fullmatch(database_user):
            raise ConfigError(f"{name}.database_user is not a safe role name")
        dump_name = _dump_name(target.get("dump_name"), name)
    elif hook == "none" and not paths:
        raise ConfigError(f"{name} needs at least one path")
    if hook != "none" and target.get("dump_name") is None:
        raise ConfigError(f"{name}.dump_name is required")
    return {
        "name": name,
        "enabled": enabled,
        "hook": hook,
        "sqlite_file": sqlite_file,
        "dump_name": dump_name,
        "container": container,
        "database_user": database_user,
        "paths": paths,
        "excludes": excludes,
    }


def _dump_name(value: object, target: str) -> str:
    if not isinstance(value, str) or not DUMP_RE.fullmatch(value):
        raise ConfigError(f"{target}.dump_name must be a plain filename")
    if value.startswith("-"):
        raise ConfigError(f"{target}.dump_name must not look like a flag")
    return value


def materialize(plan: dict, dest: Path) -> None:
    """Write a shell-safe plan directory."""
    dest.mkdir(parents=True, exist_ok=True)
    os.chmod(dest, 0o700)
    meta = {
        "HOST_LABEL": plan["host_label"],
        "HOMELAB_ROOT": plan["homelab_root"],
        "STATE_DIR": plan["state_dir"],
        "STAGING_DIR": plan["staging_dir"],
        "REPOSITORY": plan["repository"],
        "PRIMARY_TAG": plan["primary_tag"],
        "KEEP_DAILY": str(plan["retention"]["keep_daily"]),
        "KEEP_WEEKLY": str(plan["retention"]["keep_weekly"]),
        "KEEP_MONTHLY": str(plan["retention"]["keep_monthly"]),
        "KEEP_YEARLY": str(plan["retention"]["keep_yearly"]),
        "PRUNE": "1" if plan["retention"]["prune"] else "0",
        "READ_DATA_SUBSET": plan["check"]["read_data_subset"],
        "NOTIFY_ON_SUCCESS": "1" if plan["notify"]["on_success"] else "0",
        "NOTIFY_ON_FAILURE": "1" if plan["notify"]["on_failure"] else "0",
    }
    meta_lines = [f"{key}={shlex.quote(value)}" for key, value in meta.items()]
    _write(dest / "meta.env", "\n".join(meta_lines) + "\n")
    _write(dest / "global-excludes", "\n".join(plan["global_excludes"]) + "\n")
    _write(dest / "tags", "\n".join(plan["tags"]) + "\n")
    names = [target["name"] for target in plan["targets"]]
    _write(dest / "targets.list", "\n".join(names) + "\n")
    for target in plan["targets"]:
        folder = dest / "targets" / target["name"]
        folder.mkdir(parents=True, exist_ok=True)
        _write(folder / "hook", target["hook"] + "\n")
        _write(folder / "sqlite_file", target["sqlite_file"] + "\n")
        _write(folder / "dump_name", target["dump_name"] + "\n")
        _write(folder / "container", target["container"] + "\n")
        _write(folder / "database_user", target["database_user"] + "\n")
        _write(folder / "paths", "\n".join(target["paths"]) + ("\n" if target["paths"] else ""))
        _write(
            folder / "excludes",
            "\n".join(target["excludes"]) + ("\n" if target["excludes"] else ""),
        )


def _write(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8")
    os.chmod(path, 0o600)


def parse_summary(text: str) -> dict:
    found = None
    for line in text.splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict) and obj.get("snapshot_id"):
            found = obj
    if not found:
        raise ConfigError("restic summary did not include a snapshot id")
    return found


def main(argv: list[str]) -> int:
    if len(argv) < 2 or argv[1] in {"-h", "--help"}:
        print(
            "usage: load_config.py plan <config> <dest> | validate <config> | summary <json> | scrub",
            file=sys.stderr,
        )
        return 2
    command = argv[1]
    try:
        if command == "plan":
            if len(argv) != 4:
                raise ConfigError("plan expects <config> <dest>")
            plan = load_plan(Path(argv[2]))
            materialize(plan, Path(argv[3]))
            return 0
        if command == "validate":
            if len(argv) != 3:
                raise ConfigError("validate expects <config>")
            load_plan(Path(argv[2]))
            print("ok")
            return 0
        if command == "summary":
            if len(argv) != 3:
                raise ConfigError("summary expects <json>")
            summary = parse_summary(Path(argv[2]).read_text(encoding="utf-8"))
            duration = float(summary.get("total_duration") or 0)
            added = int(summary.get("data_added") or 0)
            snapshot_id = str(summary["snapshot_id"])
            if not re.fullmatch(r"[0-9a-fA-F]{8,64}", snapshot_id):
                raise ConfigError("unexpected snapshot id")
            print(f"{snapshot_id}\t{added}\t{duration:.1f}")
            return 0
        if command == "scrub":
            sys.stdout.write(scrub(sys.stdin.read()))
            return 0
    except ConfigError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    print(f"error: unknown command {command}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
