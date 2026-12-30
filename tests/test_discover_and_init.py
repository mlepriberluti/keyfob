"""Tests for SSO account/role auto-discovery, `init`, and `remove-profile`."""

import json
from datetime import datetime, timedelta, timezone

import pytest

from keyfob.config import AccountsConfig
from keyfob.discover import discover_accounts, emit_discovery_result, suggest_profile_name
from keyfob.errors import ExitCode, KeyfobError
from keyfob.sso import SSOSession


class _StubDiscoverySSOClient:
    def list_accounts(self, accessToken, nextToken=None):
        if nextToken is None:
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
    )
    payload = json.loads(capsys.readouterr().out)
    assert payload["sso_start_url"] == "https://example.awsapps.com/start"
    assert payload["sso_region"] == "eu-west-1"
    assert payload["sso_session_name"] == "keyfob"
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

    # With --force, overwrites cleanly.
    third = run_cli(
        "init",
        "--start-url",
        "https://example.awsapps.com/start",
        "--region",
        "us-east-1",
        "--force",
        config=target,
    )
    assert third.returncode == ExitCode.SUCCESS, third.stderr
    assert AccountsConfig(target).sso_region == "us-east-1"


def test_remove_profile_deletes_and_rejects_unknown(run_cli, tmp_config):
    result = run_cli("remove-profile", "beta", config=tmp_config)
    assert result.returncode == ExitCode.SUCCESS, result.stderr
    assert [p["profile"] for p in AccountsConfig(tmp_config).get_profiles()] == ["alpha"]

    missing = run_cli("remove-profile", "does-not-exist", config=tmp_config)
    assert missing.returncode == ExitCode.USAGE_ERROR
