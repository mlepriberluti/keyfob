"""Hermetic test isolation for keyfob.

No test can touch the developer's real ~/.aws, ~/.config/keyfob, or ~/.keyfob.
"""

import json
import os
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parents[1]
_REAL_AWS_DIR = (Path.home() / ".aws").resolve()

_AWS_ENV_PREFIXES = ("AWS_",)
_EXTRA_ENV_TO_CLEAR = (
    "KEYFOB_CONFIG",
    "KEYFOB_AWS_DIR",
    "KEYFOB_HOME",
    "KEYFOB_LOG_DIR",
    "XDG_CONFIG_HOME",
)


@pytest.fixture(autouse=True)
def _isolate_filesystem_roots(tmp_path, monkeypatch):
    for key in list(os.environ):
        if key.startswith(_AWS_ENV_PREFIXES) or key in _EXTRA_ENV_TO_CLEAR:
            monkeypatch.delenv(key, raising=False)

    home = tmp_path / "home"
    aws_dir = home / ".aws"
    (aws_dir / "sso" / "cache").mkdir(parents=True)

    monkeypatch.setenv("HOME", str(home))
    monkeypatch.setenv("XDG_CONFIG_HOME", str(home / ".config"))
    monkeypatch.setenv("KEYFOB_AWS_DIR", str(aws_dir))
    monkeypatch.setenv("KEYFOB_HOME", str(home / ".keyfob"))
    monkeypatch.setenv("PYTHONPATH", str(REPO))

    if not os.environ.get("KEYFOB_ALLOW_REAL_HOME"):
        from keyfob import paths

        resolved = paths.aws_dir().resolve()
        assert resolved != _REAL_AWS_DIR, (
            f"test isolation failed: keyfob resolved its AWS directory to the real "
            f"{_REAL_AWS_DIR}. Refusing to run."
        )

    return home


@pytest.fixture
def fake_home(_isolate_filesystem_roots):
    return _isolate_filesystem_roots


@pytest.fixture
def tmp_config(tmp_path):
    path = tmp_path / "accounts.yaml"
    path.write_text(
        textwrap.dedent("""\
        # example config
        sso_start_url: https://example.awsapps.com/start
        sso_region: eu-west-1
        profiles:
          # dev
          - profile: alpha
            account_id: "111111111111"   # dev
            role_name: PowerUserAccess
            enabled: true
          - profile: beta
            account_id: "222222222222"
            role_name: ${BETA_ROLE}
            enabled: false
        """)
    )
    return path


@pytest.fixture
def run_cli(tmp_config):
    def _run(*args, config=None):
        return subprocess.run(
            [sys.executable, "-m", "keyfob", "--config", str(config or tmp_config), *args],
            capture_output=True,
            text=True,
            cwd=REPO,
            env=os.environ.copy(),
            timeout=60,
        )

    return _run


@pytest.fixture
def write_sso_token(fake_home):
    def _write(
        start_url="https://example.awsapps.com/start",
        expires_at=None,
        body=None,
        session_name="keyfob",
        refreshable=False,
        registration_expires_at=None,
    ):
        import hashlib

        key = session_name or start_url
        digest = hashlib.sha1(key.encode("utf-8")).hexdigest()
        path = fake_home / ".aws" / "sso" / "cache" / f"{digest}.json"
        if body is not None:
            path.write_text(body)
            return path

        token = {"accessToken": "test-token", "expiresAt": expires_at}
        if refreshable:
            token.update(
                {
                    "refreshToken": "test-refresh-token",
                    "clientId": "test-client-id",
                    "clientSecret": "test-client-secret",
                    "registrationExpiresAt": registration_expires_at
                    or "2099-01-01T00:00:00Z",
                }
            )
        path.write_text(json.dumps(token))
        return path

    return _write
