"""Config loader tests. No live homelab data."""

from __future__ import annotations

import os
import re
import subprocess
import sys
from pathlib import Path

import pytest
import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))

import load_config  # noqa: E402

EXAMPLE = ROOT / "backup.example.yml"

# The hostname is split so this file does not contain the live name it searches for.
_LIVE_HOSTNAME = "IUse" + "ArchBTW"
SECRET_RES = (
    re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b"),
    re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"),
    re.compile(re.escape(_LIVE_HOSTNAME)),
    re.compile(r"ts\.net", re.IGNORECASE),
    re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----"),
    re.compile(r"\bghp_[A-Za-z0-9]{20,}"),
    re.compile(r"\bgithub_pat_[A-Za-z0-9_]{20,}"),
    re.compile(r"\bAKIA[0-9A-Z]{16}\b"),
)


@pytest.fixture
def env_repo(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> str:
    repo = str(tmp_path / "repo")
    monkeypatch.setenv("RESTIC_REPOSITORY", repo)
    return repo


def test_example_plan_uses_env_repository(env_repo: str) -> None:
    plan = load_config.load_plan(EXAMPLE)
    assert plan["repository"] == env_repo
    assert plan["host_label"] == "homelab"
    assert plan["homelab_root"] == "/opt/homelab"
    names = [target["name"] for target in plan["targets"]]
    assert names == [
        "vaultwarden",
        "immich-postgres",
        "immich-library",
        "mealie",
        "compose-config",
    ]
    vault = plan["targets"][0]
    assert vault["hook"] == "sqlite-vacuum"
    assert vault["sqlite_file"] == "/opt/homelab/vaultwarden/data/db.sqlite3"
    assert vault["dump_name"] == "vaultwarden.sqlite3"
    immich = plan["targets"][1]
    assert immich["hook"] == "pg-dumpall"
    assert immich["container"] == "immich_postgres"
    assert plan["retention"] == {
        "keep_daily": 7,
        "keep_weekly": 4,
        "keep_monthly": 6,
        "keep_yearly": 1,
        "prune": True,
    }
    assert plan["check"]["read_data_subset"] == "5%"
    assert "**/.env" in plan["global_excludes"]
    assert "**/SECRETS.md" in plan["global_excludes"]
    assert "**/certs/**" in plan["global_excludes"]
    assert "**/*.pem" not in plan["global_excludes"]
    for target in plan["targets"]:
        assert "**/*.pem" not in target["excludes"]
        for path in target["paths"]:
            assert path.startswith("/opt/homelab/")
            assert "/home/" not in path


def test_yaml_repository_is_used_when_env_is_unset(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv("RESTIC_REPOSITORY", raising=False)
    plan = load_config.load_plan(EXAMPLE)
    assert plan["repository"] == "/var/lib/homelab-backup/repo"


def test_env_repository_overrides_yaml(env_repo: str) -> None:
    plan = load_config.load_plan(EXAMPLE)
    assert plan["repository"] == env_repo


def test_rejects_password_key(tmp_path: Path, env_repo: str) -> None:
    del env_repo
    raw = yaml.safe_load(EXAMPLE.read_text(encoding="utf-8"))
    raw["restic"]["password"] = "change-me"
    path = tmp_path / "backup.yml"
    path.write_text(yaml.safe_dump(raw), encoding="utf-8")
    with pytest.raises(load_config.ConfigError, match="environment"):
        load_config.load_plan(path)


def test_rejects_embedded_repository_credentials(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RESTIC_REPOSITORY", "rest:https://user:secret@backup/homelab")
    with pytest.raises(load_config.ConfigError, match="credentials"):
        load_config.load_plan(EXAMPLE)


def test_rejects_repository_overlapping_staging(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv("RESTIC_REPOSITORY", "/var/lib/homelab-backup/staging/repo")
    with pytest.raises(load_config.ConfigError, match="overlap"):
        load_config.load_plan(EXAMPLE)


def test_rejects_bad_read_data_subset(tmp_path: Path, env_repo: str) -> None:
    del env_repo
    raw = yaml.safe_load(EXAMPLE.read_text(encoding="utf-8"))
    raw["check"]["read_data_subset"] = "5%;touch"
    path = tmp_path / "backup.yml"
    path.write_text(yaml.safe_dump(raw), encoding="utf-8")
    with pytest.raises(load_config.ConfigError, match="read_data_subset"):
        load_config.load_plan(path)


def test_disabled_targets_are_omitted(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    repo = tmp_path / "repo"
    monkeypatch.setenv("RESTIC_REPOSITORY", str(repo))
    text = f"""
homelab_root: /opt/homelab
host_label: homelab
state_dir: {tmp_path}/state
staging_dir: {tmp_path}/state/staging
targets:
  - name: vaultwarden
    enabled: false
    hook: sqlite-vacuum
    sqlite_file: "{{homelab_root}}/vaultwarden/data/db.sqlite3"
    dump_name: vaultwarden.sqlite3
    paths:
      - "{{homelab_root}}/vaultwarden/data"
  - name: mealie
    hook: sqlite-vacuum
    sqlite_file: "{{homelab_root}}/mealie/data/mealie.db"
    dump_name: mealie.sqlite3
    paths:
      - "{{homelab_root}}/mealie/data"
"""
    path = tmp_path / "backup.yml"
    path.write_text(text, encoding="utf-8")
    plan = load_config.load_plan(path)
    assert [target["name"] for target in plan["targets"]] == ["mealie"]


def test_materialize_meta_env_sources_cleanly(tmp_path: Path, env_repo: str) -> None:
    dest = tmp_path / "plan"
    plan = load_config.load_plan(EXAMPLE)
    load_config.materialize(plan, dest)
    meta = (dest / "meta.env").read_text(encoding="utf-8")
    assert "test-password" not in meta
    assert env_repo in meta
    quoted = subprocess.run(
        [
            "bash",
            "-c",
            'set -a; source "$1"; set +a; printf %s "$HOST_LABEL"',
            "bash",
            str(dest / "meta.env"),
        ],
        check=True,
        capture_output=True,
        text=True,
    )
    assert quoted.stdout == "homelab"
    mode = (dest / "meta.env").stat().st_mode & 0o777
    assert mode == 0o600


def test_summary_parser_uses_the_last_snapshot_id() -> None:
    text = "\n".join(
        [
            '{"message_type":"status","seconds_elapsed":1}',
            '{"message_type":"summary","snapshot_id":"abc123def456","data_added":20,"total_duration":1.26}',
        ]
    )
    summary = load_config.parse_summary(text)
    assert summary["snapshot_id"] == "abc123def456"


def test_scrub_redacts_secrets() -> None:
    raw = "RESTIC_PASSWORD=super-secret Authorization: Bearer abc123 https://user:pw@backup/x"
    cleaned = load_config.scrub(raw)
    assert "super-secret" not in cleaned
    assert "abc123" not in cleaned
    assert "pw@" not in cleaned
    assert "[redacted]" in cleaned


def test_published_tree_has_no_live_secrets() -> None:
    skipped = {".git", ".pytest_cache", "__pycache__"}
    offenders: list[str] = []
    for path in ROOT.rglob("*"):
        if not path.is_file():
            continue
        if any(part in skipped for part in path.parts):
            continue
        text = path.read_text(encoding="utf-8", errors="replace")
        for pattern in SECRET_RES:
            if pattern.search(text):
                offenders.append(f"{path.relative_to(ROOT)}: {pattern.pattern}")
    assert offenders == []


def test_cli_validate_ok(env_repo: str) -> None:
    result = subprocess.run(
        [sys.executable, str(ROOT / "lib" / "load_config.py"), "validate", str(EXAMPLE)],
        check=False,
        capture_output=True,
        text=True,
        env={**os.environ, "RESTIC_REPOSITORY": env_repo},
    )
    assert result.returncode == 0
    assert result.stdout.strip() == "ok"
