"""check_config: validates the remote configuration without leaking values (subprocess, like test_server.py)."""

import os
import subprocess
import sys

BASE_ENV = {
    "PUBLIC_URL": "https://bring.example.com",
    "MCP_PASSWORD": "x" * 24,
    "BRING_EMAIL": "me@example.com",
    "BRING_PASSWORD": "bring-secret-value",
}


def _check(tmp_path, **env):
    full = {**os.environ, **BASE_ENV, "DATA_DIR": str(tmp_path / "real"), **env}
    full = {k: v for k, v in full.items() if v is not None}
    return subprocess.run(
        [sys.executable, "-m", "bring_mcp.check_config"], capture_output=True, text=True, env=full
    )


def test_ok(tmp_path):
    r = _check(tmp_path)
    assert r.returncode == 0, r.stderr
    assert r.stdout.strip() == "config ok"
    assert not (tmp_path / "real").exists(), "the real data directory must not be touched"


def test_short_password(tmp_path):
    secret = "too-short-secret"
    r = _check(tmp_path, MCP_PASSWORD=secret)
    assert r.returncode == 1
    assert r.stderr.strip() == "invalid configuration: MCP_PASSWORD must be at least 20 characters"
    assert secret not in r.stdout + r.stderr


def test_missing_bring_password(tmp_path):
    r = _check(tmp_path, BRING_PASSWORD=None)
    assert r.returncode == 1
    assert r.stderr.strip() == "invalid configuration: BRING_EMAIL and BRING_PASSWORD must be set"


def test_other_error_reports_type_only(tmp_path):
    r = _check(tmp_path, PORT="not-a-number")
    assert r.returncode == 1
    assert r.stderr.strip() == "invalid configuration: ValueError while loading the server"
    assert BASE_ENV["BRING_PASSWORD"] not in r.stdout + r.stderr
