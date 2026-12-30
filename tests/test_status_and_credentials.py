"""status.py JSON contract and credentials.py error handling."""

import json
from datetime import datetime, timedelta, timezone

import pytest
from botocore.exceptions import ClientError

from keyfob.awsfiles import AWSFilesManager
from keyfob.config import AccountsConfig
from keyfob.credentials import CredentialsManager, _aws_error_message, fetch_role_credentials
from keyfob.errors import ExitCode, KeyfobError
from keyfob.sso import SSOSession
from keyfob.status import check_status

CONFIG = """\
sso_start_url: https://example.awsapps.com/start
sso_region: eu-west-1
profiles:
  - profile: alpha
    account_id: "111111111111"
    role_name: Role
    enabled: true
  - profile: beta
    account_id: "222222222222"
    role_name: Role
    enabled: false
"""


@pytest.fixture
def parts(tmp_path):
    path = tmp_path / "accounts.yaml"
    path.write_text(CONFIG)
    config = AccountsConfig(path)
    sso = SSOSession(config.sso_start_url, config.sso_region, config.sso_session_name)
    aws_mgr = AWSFilesManager(aws_dir=tmp_path / "aws")
    return config, sso, aws_mgr


def test_status_json_shape(parts, capsys):
    config, sso, aws_mgr = parts
    check_status(config, sso, aws_mgr, json_output=True)

    payload = json.loads(capsys.readouterr().out)
    assert set(payload) == {"sso", "tenants", "global_ca_bundle", "default_profile", "profiles"}
    assert payload["default_profile"] is None
    assert payload["global_ca_bundle"] is None
    assert len(payload["tenants"]) == 1
    assert set(payload["sso"]) == {
        "start_url",
        "region",
        "valid",
        "expires_at",
        "session_name",
        "refreshable",
    }
    assert payload["sso"]["refreshable"] is False
    assert len(payload["profiles"]) == 2
    for profile in payload["profiles"]:
        assert set(profile) == {
            "name",
            "tenant",
            "account_id",
            "role_name",
            "enabled",
            "credentials_expiration",
        }
        assert isinstance(profile["account_id"], str)


def test_status_human_output_goes_to_stderr(parts, capsys):
    config, sso, aws_mgr = parts
    check_status(config, sso, aws_mgr, json_output=False)
    assert capsys.readouterr().out == ""


def test_status_reports_valid_expired_and_corrupt_tokens(parts, write_sso_token, capsys):
    config, sso, aws_mgr = parts
    future = (datetime.now(timezone.utc) + timedelta(hours=4)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=future)
    check_status(config, sso, aws_mgr, json_output=True)
    assert json.loads(capsys.readouterr().out)["sso"]["valid"] is True

    past = (datetime.now(timezone.utc) - timedelta(hours=1)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=past)
    check_status(config, sso, aws_mgr, json_output=True)
    assert json.loads(capsys.readouterr().out)["sso"]["valid"] is False

    write_sso_token(body="NOT JSON")
    check_status(config, sso, aws_mgr, json_output=True)
    payload = json.loads(capsys.readouterr().out)
    assert payload["sso"]["valid"] is False
    assert payload["sso"]["expires_at"] is None


def test_status_surfaces_credential_expiry(parts, capsys):
    config, sso, aws_mgr = parts
    creds = aws_mgr.read_credentials()
    creds.add_section("alpha")
    creds.set("alpha", "x_credentials_expiration", "2026-08-05T06:57:53Z")
    aws_mgr.write_credentials(creds)

    check_status(config, sso, aws_mgr, json_output=True)
    payload = json.loads(capsys.readouterr().out)
    alpha = next(p for p in payload["profiles"] if p["name"] == "alpha")
    assert alpha["credentials_expiration"] == "2026-08-05T06:57:53Z"


def test_missing_or_corrupt_token_requires_login(parts, write_sso_token):
    _, sso, _ = parts
    manager = CredentialsManager(sso)
    with pytest.raises(KeyfobError) as excinfo:
        manager.get_access_token()
    assert excinfo.value.code == ExitCode.SSO_LOGIN_REQUIRED

    write_sso_token(body=json.dumps({"clientId": "x", "clientSecret": "y"}))
    with pytest.raises(KeyfobError) as excinfo:
        manager.get_access_token()
    assert excinfo.value.code == ExitCode.SSO_LOGIN_REQUIRED


def test_fetch_role_credentials_propagates_failure():
    class _Client:
        def get_role_credentials(self, **_):
            raise ClientError({"Error": {"Code": "AccessDenied", "Message": "no"}}, "Op")

    with pytest.raises(ClientError):
        fetch_role_credentials(_Client(), "token", "111111111111", "Role")


def test_aws_error_message_surfaces_code():
    error = ClientError({"Error": {"Code": "AccessDenied", "Message": "nope"}}, "Op")
    assert "AccessDenied" in _aws_error_message(error)
    assert "ValueError" in _aws_error_message(ValueError("boom"))


CREDS = {
    "accessKeyId": "ASIAEXAMPLE",
    "secretAccessKey": "secret",
    "sessionToken": "token",
    "expiration": 1_800_000_000_123,
}

PROFILES = [
    {"profile": "alpha", "account_id": "111111111111", "role_name": "Role"},
    {"profile": "beta", "account_id": "222222222222", "role_name": "Role"},
    {"profile": "gamma", "account_id": "333333333333", "role_name": "Role"},
]


class _StubClient:
    def __init__(self, failures=()):
        self.failures = set(failures)
        self.calls = []

    def get_role_credentials(self, roleName, accountId, accessToken):
        self.calls.append(accountId)
        if accountId in self.failures:
            raise ClientError({"Error": {"Code": "AccessDenied", "Message": "no"}}, "Op")
        return {"roleCredentials": dict(CREDS)}


@pytest.fixture
def ready_manager(parts, write_sso_token, monkeypatch):
    _, sso, _ = parts
    future = (datetime.now(timezone.utc) + timedelta(hours=4)).isoformat().replace("+00:00", "Z")
    write_sso_token(expires_at=future)

    def _make(failures=()):
        client = _StubClient(failures)
        monkeypatch.setattr(sso, "get_sso_client", lambda: client)
        return CredentialsManager(sso), client

    return _make


def test_fetch_all_handles_success_and_partial_failures(ready_manager):
    manager, _ = ready_manager(failures={"222222222222"})
    results, errors = manager.fetch_all(PROFILES)

    assert set(results) == {"alpha", "gamma"}
    assert set(errors) == {"beta"}
    assert "AccessDenied" in errors["beta"]


def test_credential_process_json_shape(ready_manager, capsys):
    manager, _ = ready_manager()
    manager.print_credential_process("111111111111", "Role")

    payload = json.loads(capsys.readouterr().out)
    assert payload["Version"] == 1
    assert set(payload) == {
        "Version",
        "AccessKeyId",
        "SecretAccessKey",
        "SessionToken",
        "Expiration",
    }
    assert payload["Expiration"].endswith("Z")
    assert "." not in payload["Expiration"]
