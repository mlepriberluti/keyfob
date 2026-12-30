"""Scale, stress, and edge-case tests for large AWS organizations (100-300+ profiles)."""

import json
from datetime import datetime, timedelta, timezone

from botocore.exceptions import ClientError

from keyfob.awsfiles import AWSFilesManager
from keyfob.config import AccountsConfig, write_new_config
from keyfob.credentials import CredentialsManager
from keyfob.discover import discover_accounts_cached
from keyfob.errors import ExitCode
from keyfob.sso import SSOSession
from keyfob.status import check_status


class _LargeOrgSSOClient:
    """Simulates a 150-account, 300-role AWS IAM Identity Center organization."""

    def __init__(self, account_count: int = 150):
        self.account_count = account_count
        self.list_accounts_calls = 0

    def list_accounts(self, accessToken, nextToken=None):
        page_size = 50
        start = int(nextToken) if nextToken else 0
        if start == 0:
            self.list_accounts_calls += 1
        end = min(start + page_size, self.account_count)
        items = []
        for idx in range(start, end):
            # Intentionally create duplicate account display names every 10 accounts
            # to exercise unique slug suffixing.
            name = "Shared Platform" if idx % 10 == 0 else f"Workload Account {idx:03d}"
            items.append(
                {
                    "accountId": f"{idx:012d}",
                    "accountName": name,
                    "emailAddress": f"aws-{idx:03d}@example.com",
                }
            )
        resp: dict = {"accountList": items}
        if end < self.account_count:
            resp["nextToken"] = str(end)
        return resp

    def list_account_roles(self, accessToken, accountId, nextToken=None):
        return {
            "roleList": [
                {"roleName": "PowerUserAccess"},
                {"roleName": "ReadOnlyAccess"},
            ]
        }


def test_300_profiles_config_status_and_aws_files(tmp_path, capsys):
    """300 profiles (including leading-zero IDs and 64-char names) load, write, and report cleanly."""
    max_len_name = "p-" + ("a" * 62)
    assert len(max_len_name) == 64

    profiles = [
        {
            "profile": max_len_name,
            "account_id": "000000000123",
            "role_name": "CloudAdministrator",
            "enabled": True,
        }
    ]
    for i in range(1, 300):
        profiles.append(
            {
                "profile": f"org-workload-{i:03d}",
                "account_id": f"{100000000000 + i:012d}",
                "role_name": "ReadOnlyAccess" if i % 2 == 0 else "PowerUserAccess",
                "enabled": i % 5 != 0,
            }
        )

    cfg_path = tmp_path / "accounts.yaml"
    write_new_config(
        path=cfg_path,
        sso_start_url="https://example.awsapps.com/start",
        sso_region="eu-west-1",
        profiles=profiles,
        default_profile=max_len_name,
    )

    cfg = AccountsConfig(cfg_path)
    assert len(cfg.get_profiles()) == 300
    assert cfg.default_profile == max_len_name
    assert cfg.get_profiles()[0]["account_id"] == "000000000123"

    aws_mgr = AWSFilesManager(aws_dir=tmp_path / "aws")
    aws_mgr.update_config(cfg.sso_start_url, cfg.sso_region, cfg.get_profiles(only_enabled=True))

    creds = aws_mgr.read_credentials()
    for p in cfg.get_profiles(only_enabled=True):
        name = p["profile"]
        creds.add_section(name)
        creds.set(name, "aws_access_key_id", f"ASIA{p['account_id']}")
        creds.set(name, "aws_secret_access_key", "sec%ret=val/ue+1")
        creds.set(name, "aws_session_token", "tok%%en==/++")
        creds.set(name, "x_credentials_expiration", "2026-12-30T22:00:00Z")
    assert aws_mgr.sync_default_credentials(creds, cfg.default_profile) is True
    aws_mgr.write_credentials(creds)

    reloaded = aws_mgr.read_credentials()
    assert reloaded.get("default", "aws_access_key_id") == "ASIA000000000123"
    assert reloaded.get("default", "aws_secret_access_key") == "sec%ret=val/ue+1"
    assert reloaded.get("default", "aws_session_token") == "tok%%en==/++"

    sso = SSOSession(cfg.sso_start_url, cfg.sso_region, cfg.sso_session_name)
    check_status(cfg, sso, aws_mgr, json_output=True)
    payload = json.loads(capsys.readouterr().out)
    assert len(payload["profiles"]) == 300
    assert payload["default_profile"] == max_len_name
    assert payload["profiles"][0]["account_id"] == "000000000123"


def test_discover_300_roles_handles_slug_collisions_and_cache(write_sso_token, monkeypatch):
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=future)

    client = _LargeOrgSSOClient(account_count=150)
    monkeypatch.setattr(sso, "get_sso_client", lambda: client)

    accounts, from_cache, _ = discover_accounts_cached(sso, non_interactive=True)
    assert from_cache is False
    assert len(accounts) == 150
    all_slugs = [r["suggested_profile"] for a in accounts for r in a["roles"]]
    assert len(all_slugs) == 300
    assert len(set(all_slugs)) == 300
    assert all(1 <= len(slug) <= 64 for slug in all_slugs)

    # Cached replay should serve all 150 accounts without hitting AWS again.
    accounts_cached, from_cache2, _ = discover_accounts_cached(sso, non_interactive=True)
    assert from_cache2 is True
    assert len(accounts_cached) == 150
    assert client.list_accounts_calls == 1


def test_batch_add_profile_atomic_and_rejects_duplicates(run_cli, tmp_config, tmp_path):
    batch = [
        {
            "profile": f"batch-{i:03d}",
            "account_id": f"{300000000000 + i:012d}",
            "role_name": "ReadOnlyAccess",
            "enabled": True,
        }
        for i in range(80)
    ]
    batch_file = tmp_path / "batch.json"
    batch_file.write_text(json.dumps(batch))

    res = run_cli("add-profile", "--profiles-json", str(batch_file), config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr

    cfg = AccountsConfig(tmp_config)
    names = [p["profile"] for p in cfg.get_profiles()]
    assert len(names) == 82  # alpha, beta + 80 new
    assert names[2] == "batch-000"
    assert names[-1] == "batch-079"
    assert isinstance(cfg.get_profiles()[-1]["account_id"], str)

    # Batch containing a duplicate fails atomically with no partial writes.
    bad_batch = [
        {"profile": "fresh-one", "account_id": "999999999991", "role_name": "Role"},
        {"profile": "alpha", "account_id": "999999999992", "role_name": "Role"},
    ]
    bad_file = tmp_path / "bad_batch.json"
    bad_file.write_text(json.dumps(bad_batch))

    bad_res = run_cli("add-profile", "--profiles-json", str(bad_file), config=tmp_config)
    assert bad_res.returncode == ExitCode.USAGE_ERROR
    assert "fresh-one" not in {p["profile"] for p in AccountsConfig(tmp_config).get_profiles()}


def test_fetch_all_250_profiles_with_partial_failures(write_sso_token, monkeypatch):
    sso = SSOSession("https://example.awsapps.com/start", "eu-west-1", "keyfob")
    future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=future)

    class _ThrottlingStubClient:
        def get_role_credentials(self, roleName, accountId, accessToken):
            if int(accountId) % 10 == 0:
                raise ClientError(
                    {"Error": {"Code": "TooManyRequestsException", "Message": "Rate exceeded"}},
                    "GetRoleCredentials",
                )
            return {
                "roleCredentials": {
                    "accessKeyId": f"ASIA{accountId}",
                    "secretAccessKey": "secret",
                    "sessionToken": "token",
                    "expiration": 1_800_000_000_000,
                }
            }

    monkeypatch.setattr(sso, "get_sso_client", lambda: _ThrottlingStubClient())
    profiles = [
        {"profile": f"acct-{i:03d}", "account_id": f"{100000000000 + i:012d}", "role_name": "Role"}
        for i in range(250)
    ]

    results, errors = CredentialsManager(sso).fetch_all(profiles)
    assert len(results) == 225
    assert len(errors) == 25
    assert all("TooManyRequestsException" in msg for msg in errors.values())


def test_renew_with_all_profiles_disabled_is_clean_noop(run_cli, tmp_path):
    cfg_path = tmp_path / "all_disabled.yaml"
    write_new_config(
        path=cfg_path,
        sso_start_url="https://example.awsapps.com/start",
        sso_region="eu-west-1",
        profiles=[
            {
                "profile": "disabled-dev",
                "account_id": "111111111111",
                "role_name": "ReadOnlyAccess",
                "enabled": False,
            }
        ],
    )
    res = run_cli("--non-interactive", "renew", config=cfg_path)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
