"""Tests for SSO account/role auto-discovery, caching, `init`, `set-default`, and `remove-profile`."""

import json
from datetime import datetime, timedelta, timezone

import pytest

from keyfob import paths
from keyfob.awsfiles import AWSFilesManager
from keyfob.config import AccountsConfig
from keyfob.discover import (
    discover_accounts,
    discover_accounts_cached,
    emit_discovery_result,
    read_discovery_cache,
    suggest_profile_name,
)
from keyfob.errors import ExitCode, KeyfobError
from keyfob.sso import SSOSession


class _StubDiscoverySSOClient:
    def __init__(self):
        self.list_accounts_calls = 0

    def list_accounts(self, accessToken, nextToken=None):
        if nextToken is None:
            self.list_accounts_calls += 1
            return {
                "accountList": [
                    {
                        "accountId": "222222222222",
                        "accountName": "Production EU",
                        "emailAddress": "prod@example.com",
                    }
                ],
                "nextToken": "page-2",
            }
        return {
            "accountList": [
                {
                    "accountId": "111111111111",
                    "accountName": "Dev Sandbox",
                    "emailAddress": "dev@example.com",
                }
            ]
        }

    def list_account_roles(self, accessToken, accountId, nextToken=None):
        if accountId == "111111111111":
            return {"roleList": [{"roleName": "PowerUserAccess"}]}
        if nextToken is None:
            return {
                "roleList": [{"roleName": "AdministratorAccess"}],
                "nextToken": "roles-2",
            }
        return {"roleList": [{"roleName": "ReadOnlyAccess"}]}


def test_suggest_profile_name_slugifies_cleanly():
    assert suggest_profile_name("Dev Sandbox", "111111111111", "PowerUserAccess") == "dev-sandbox"
    assert (
        suggest_profile_name(
            "Production EU", "222222222222", "ReadOnlyAccess", include_role=True
        )
        == "production-eu-readonlyaccess"
    )


def test_discover_accounts_paginates_and_builds_unique_slugs(write_sso_token, monkeypatch):
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=future)
    monkeypatch.setattr(sso, "get_sso_client", lambda: _StubDiscoverySSOClient())

    accounts = discover_accounts(sso, non_interactive=True)
    assert [a["account_id"] for a in accounts] == ["111111111111", "222222222222"]
    assert accounts[0]["roles"] == [
        {"role_name": "PowerUserAccess", "suggested_profile": "dev-sandbox"}
    ]
    assert [r["role_name"] for r in accounts[1]["roles"]] == [
        "AdministratorAccess",
        "ReadOnlyAccess",
    ]
    assert [r["suggested_profile"] for r in accounts[1]["roles"]] == [
        "production-eu-administratoraccess",
        "production-eu-readonlyaccess",
    ]


def test_discover_accounts_cached_reuses_fresh_cache_and_respects_refresh(
    write_sso_token, monkeypatch
):
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=future)
    client = _StubDiscoverySSOClient()
    monkeypatch.setattr(sso, "get_sso_client", lambda: client)

    # First call hits AWS and persists cache with 0600 permissions.
    accounts1, from_cache1, cached_at1 = discover_accounts_cached(sso, non_interactive=True)
    assert from_cache1 is False
    assert cached_at1.endswith("Z")
    assert client.list_accounts_calls == 1
    cache_file = paths.discovery_cache_file()
    assert cache_file.exists()
    assert (cache_file.stat().st_mode & 0o077) == 0

    # Second call uses cache without calling AWS.
    accounts2, from_cache2, cached_at2 = discover_accounts_cached(sso, non_interactive=True)
    assert from_cache2 is True
    assert cached_at2 == cached_at1
    assert accounts2 == accounts1
    assert client.list_accounts_calls == 1

    # refresh=True bypasses the cache.
    accounts3, from_cache3, _ = discover_accounts_cached(
        sso, non_interactive=True, refresh=True
    )
    assert from_cache3 is False
    assert accounts3 == accounts1
    assert client.list_accounts_calls == 2

    # Different region does not match the cache.
    assert read_discovery_cache("https://example.awsapps.com/start", "us-east-1") is None

    # Expired TTL misses the cache.
    stale_payload = json.loads(cache_file.read_text())
    stale_ts = (
        (datetime.now(timezone.utc) - timedelta(hours=48))
        .replace(microsecond=0)
        .isoformat()
        .replace("+00:00", "Z")
    )
    for entry in stale_payload["tenants"].values():
        entry["cached_at"] = stale_ts
    cache_file.write_text(json.dumps(stale_payload))
    assert (
        read_discovery_cache("https://example.awsapps.com/start", "eu-west-1", ttl_seconds=3600)
        is None
    )

    # Zero TTL and corrupt cache files are ignored safely.
    assert read_discovery_cache("https://example.awsapps.com/start", "eu-west-1", ttl_seconds=0) is None
    cache_file.write_text("NOT JSON")
    assert read_discovery_cache("https://example.awsapps.com/start", "eu-west-1") is None
    cache_file.write_text(json.dumps({"sso_start_url": "https://example.awsapps.com/start", "sso_region": "eu-west-1", "cached_at": "bad-date", "accounts": []}))
    assert read_discovery_cache("https://example.awsapps.com/start", "eu-west-1") is None


def test_emit_discovery_result_human_output_goes_to_stderr(capsys):
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    emit_discovery_result(sso, [], as_json=False)
    emit_discovery_result(
        sso,
        [
            {
                "account_id": "111111111111",
                "account_name": "Dev",
                "email_address": "dev@example.com",
                "roles": [{"role_name": "ReadOnlyAccess", "suggested_profile": "dev"}],
            }
        ],
        as_json=False,
        cached=True,
        cached_at="2026-12-30T12:00:00Z",
    )
    assert capsys.readouterr().out == ""


def test_discover_non_interactive_without_token_exits_sso_login_required():
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    with pytest.raises(KeyfobError) as excinfo:
        discover_accounts(sso, non_interactive=True)
    assert excinfo.value.code == ExitCode.SSO_LOGIN_REQUIRED


def test_emit_discovery_result_json_shape(capsys):
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    emit_discovery_result(
        sso,
        [
            {
                "account_id": "111111111111",
                "account_name": "Dev",
                "email_address": "dev@example.com",
                "roles": [{"role_name": "ReadOnlyAccess", "suggested_profile": "dev"}],
            }
        ],
        as_json=True,
        cached=True,
        cached_at="2026-12-30T12:00:00Z",
    )
    payload = json.loads(capsys.readouterr().out)
    assert payload["sso_start_url"] == "https://example.awsapps.com/start"
    assert payload["sso_region"] == "eu-west-1"
    assert payload["sso_session_name"] == "keyfob"
    assert payload["cached"] is True
    assert payload["cached_at"] == "2026-12-30T12:00:00Z"
    assert len(payload["accounts"]) == 1


def test_init_creates_valid_accounts_yaml_and_respects_force(run_cli, tmp_path):
    target = tmp_path / "new_accounts.yaml"
    profiles_file = tmp_path / "profiles.json"
    profiles_file.write_text(
        json.dumps(
            [
                {
                    "profile": "dev",
                    "account_id": "111111111111",
                    "role_name": "PowerUserAccess",
                    "enabled": True,
                },
                {
                    "profile": "prod",
                    "account_id": "222222222222",
                    "role_name": "ReadOnlyAccess",
                    "enabled": False,
                },
            ]
        )
    )

    first = run_cli(
        "init",
        "--start-url",
        "https://example.awsapps.com/start",
        "--region",
        "eu-west-1",
        "--profiles-json",
        str(profiles_file),
        config=target,
    )
    assert first.returncode == ExitCode.SUCCESS, first.stderr
    cfg = AccountsConfig(target)
    assert [p["profile"] for p in cfg.get_profiles()] == ["dev", "prod"]
    assert isinstance(cfg.get_profiles()[0]["account_id"], str)

    # Set default_profile, then re-run init --force keeping 'dev': default is preserved.
    assert run_cli("set-default", "dev", config=target).returncode == ExitCode.SUCCESS
    assert AccountsConfig(target).default_profile == "dev"

    # Without --force, refuses to overwrite.
    second = run_cli(
        "init",
        "--start-url",
        "https://example.awsapps.com/start",
        "--region",
        "eu-west-1",
        config=target,
    )
    assert second.returncode == ExitCode.USAGE_ERROR

    # With --force and same profiles, preserves default_profile.
    third = run_cli(
        "init",
        "--start-url",
        "https://example.awsapps.com/start",
        "--region",
        "us-east-1",
        "--profiles-json",
        str(profiles_file),
        "--force",
        config=target,
    )
    assert third.returncode == ExitCode.SUCCESS, third.stderr
    updated = AccountsConfig(target)
    assert updated.sso_region == "us-east-1"
    assert updated.default_profile == "dev"


def test_set_default_mirrors_and_clears_credentials(run_cli, tmp_config, fake_home):
    aws_mgr = AWSFilesManager(aws_dir=fake_home / ".aws")
    creds = aws_mgr.read_credentials()
    creds.add_section("alpha")
    creds.set("alpha", "aws_access_key_id", "ASIAALPHA")
    creds.set("alpha", "aws_secret_access_key", "secret-alpha")
    creds.set("alpha", "aws_session_token", "tok-alpha")
    creds.set("alpha", "x_credentials_expiration", "2026-12-30T20:00:00Z")
    aws_mgr.write_credentials(creds)

    res = run_cli("set-default", "alpha", config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    assert AccountsConfig(tmp_config).default_profile == "alpha"

    reloaded = aws_mgr.read_credentials()
    assert reloaded.get("default", "aws_access_key_id") == "ASIAALPHA"
    assert reloaded.get("default", "x_keyfob_default_source") == "alpha"

    status_res = run_cli("status", "--json", config=tmp_config)
    assert status_res.returncode == ExitCode.SUCCESS
    assert json.loads(status_res.stdout)["default_profile"] == "alpha"

    # Unknown profile fails with USAGE_ERROR.
    bad = run_cli("set-default", "no-such-profile", config=tmp_config)
    assert bad.returncode == ExitCode.USAGE_ERROR

    # Clearing removes managed [default] and clears config field.
    cleared = run_cli("set-default", "--clear", config=tmp_config)
    assert cleared.returncode == ExitCode.SUCCESS, cleared.stderr
    assert AccountsConfig(tmp_config).default_profile is None
    assert not aws_mgr.read_credentials().has_section("default")


def test_remove_profile_clears_default_if_removed(run_cli, tmp_config, fake_home):
    aws_mgr = AWSFilesManager(aws_dir=fake_home / ".aws")
    creds = aws_mgr.read_credentials()
    creds.add_section("beta")
    creds.set("beta", "aws_access_key_id", "ASIABETA")
    creds.set("beta", "aws_secret_access_key", "secret-beta")
    aws_mgr.write_credentials(creds)

    assert run_cli("set-default", "beta", config=tmp_config).returncode == ExitCode.SUCCESS
    assert aws_mgr.read_credentials().has_section("default")

    result = run_cli("remove-profile", "beta", config=tmp_config)
    assert result.returncode == ExitCode.SUCCESS, result.stderr
    cfg = AccountsConfig(tmp_config)
    assert [p["profile"] for p in cfg.get_profiles()] == ["alpha"]
    assert cfg.default_profile is None
    assert not aws_mgr.read_credentials().has_section("default")

    missing = run_cli("remove-profile", "does-not-exist", config=tmp_config)
    assert missing.returncode == ExitCode.USAGE_ERROR


def test_reset_clears_discovery_cache(run_cli, tmp_config, fake_home):
    cache_path = fake_home / ".keyfob" / "discovery_cache.json"
    cache_path.parent.mkdir(parents=True, exist_ok=True)
    cache_path.write_text('{"accounts": []}')
    assert cache_path.exists()

    res = run_cli("reset", "--yes", config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    assert not cache_path.exists()
