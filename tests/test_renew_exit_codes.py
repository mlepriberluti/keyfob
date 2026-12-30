"""Renew exit code guarantees: failure is never reported as success."""

import configparser

import pytest
from botocore.exceptions import ClientError

from keyfob import cli
from keyfob.awsfiles import AWSFilesManager
from keyfob.credentials import CredentialsManager
from keyfob.errors import ExitCode, KeyfobError

PROFILES = [
    {"profile": "alpha", "account_id": "111111111111", "role_name": "Role", "enabled": True},
    {"profile": "beta", "account_id": "222222222222", "role_name": "Role", "enabled": True},
]

CREDS = {
    "accessKeyId": "ASIAEXAMPLE",
    "secretAccessKey": "secret",
    "sessionToken": "token",
    "expiration": 1_800_000_000_000,
}


def _client_error(code="AccessDenied"):
    return ClientError({"Error": {"Code": code, "Message": "nope"}}, "GetRoleCredentials")


class _StubCredentialsManager(CredentialsManager):
    def __init__(self, outcomes):
        self._outcomes = outcomes

    def fetch_all(self, profiles):
        results, errors = {}, {}
        for p in profiles:
            name = p["profile"]
            outcome = self._outcomes.get(name)
            if isinstance(outcome, Exception):
                errors[name] = str(outcome)
            else:
                results[name] = CREDS
        return results, errors


def _run_renew(
    tmp_path,
    outcomes,
    monkeypatch,
    sso=None,
    non_interactive=False,
    default_profile=None,
):
    aws_mgr = AWSFilesManager(aws_dir=tmp_path / "aws")
    monkeypatch.setattr(aws_mgr, "update_config", lambda *a, **k: None)

    class _Config:
        sso_start_url = "https://example.awsapps.com/start"
        sso_region = "eu-west-1"
        sso_session_name = "keyfob"

        def get_profiles(self, only_enabled=False):
            return PROFILES

    cfg = _Config()
    cfg.default_profile = default_profile

    class _SSO:
        def is_token_valid(self):
            return True

        def ensure_fresh(self, lead_seconds=900):
            return False

    class _Args:
        command = "renew"
        profile = None
        dry_run = False
        non_interactive = False

    args = _Args()
    args.non_interactive = non_interactive

    ctx = cli.Context(
        args=args,
        config=cfg,
        sso=sso or _SSO(),
        aws_mgr=aws_mgr,
        cred_mgr=_StubCredentialsManager(outcomes),
    )
    return cli._cmd_renew(ctx), aws_mgr


class _ExpiredSSO:
    def __init__(self):
        self.refresh_attempted = False

    def ensure_fresh(self, lead_seconds=900) -> bool:
        self.refresh_attempted = True
        return False

    def is_token_valid(self) -> bool:
        return False


def test_refused_silent_refresh_asks_for_sign_in(tmp_path, monkeypatch):
    sso = _ExpiredSSO()
    with pytest.raises(KeyfobError) as excinfo:
        _run_renew(tmp_path, {}, monkeypatch, sso=sso, non_interactive=True)

    assert excinfo.value.code == ExitCode.SSO_LOGIN_REQUIRED
    assert sso.refresh_attempted


def test_silent_refresh_attempted_before_giving_up(tmp_path, monkeypatch):
    class _RecoveringSSO(_ExpiredSSO):
        def __init__(self):
            super().__init__()
            self._valid = False

        def ensure_fresh(self, lead_seconds=900) -> bool:
            self.refresh_attempted = True
            self._valid = True
            return True

        def is_token_valid(self) -> bool:
            return self._valid

    sso = _RecoveringSSO()
    code, _ = _run_renew(
        tmp_path, {"alpha": CREDS, "beta": CREDS}, monkeypatch, sso=sso, non_interactive=True
    )

    assert sso.refresh_attempted
    assert code == ExitCode.SUCCESS


def test_all_profiles_succeed_exits_success(tmp_path, monkeypatch):
    code, _ = _run_renew(tmp_path, {"alpha": CREDS, "beta": CREDS}, monkeypatch)
    assert code == ExitCode.SUCCESS


def test_one_profile_fails_exits_partial_success(tmp_path, monkeypatch):
    code, _ = _run_renew(tmp_path, {"alpha": CREDS, "beta": _client_error()}, monkeypatch)
    assert code == ExitCode.PARTIAL_SUCCESS


def test_all_profiles_fail_exits_failure(tmp_path, monkeypatch):
    code, _ = _run_renew(
        tmp_path, {"alpha": _client_error(), "beta": _client_error()}, monkeypatch
    )
    assert code == ExitCode.FAILURE


def test_successful_profiles_still_written_on_partial_failure(tmp_path, monkeypatch):
    _, aws_mgr = _run_renew(tmp_path, {"alpha": CREDS, "beta": _client_error()}, monkeypatch)
    creds = aws_mgr.read_credentials()
    assert creds.has_section("alpha")
    assert creds.get("alpha", "aws_access_key_id") == "ASIAEXAMPLE"


def test_failed_profile_drops_stale_expiry(tmp_path, monkeypatch):
    aws_dir = tmp_path / "aws"
    aws_dir.mkdir(parents=True)
    existing = configparser.RawConfigParser()
    existing.add_section("beta")
    existing.set("beta", "aws_access_key_id", "OLDKEY")
    existing.set("beta", "x_credentials_expiration", "2020-01-01T00:00:00Z")
    with open(aws_dir / "credentials", "w") as f:
        existing.write(f)

    _, aws_mgr = _run_renew(tmp_path, {"alpha": CREDS, "beta": _client_error()}, monkeypatch)
    creds = aws_mgr.read_credentials()
    assert not creds.has_option("beta", "x_credentials_expiration")


def test_expiry_has_no_fractional_seconds(tmp_path, monkeypatch):
    _, aws_mgr = _run_renew(tmp_path, {"alpha": CREDS, "beta": CREDS}, monkeypatch)
    value = aws_mgr.read_credentials().get("alpha", "x_credentials_expiration")
    assert value.endswith("Z")
    assert "." not in value


@pytest.mark.parametrize("ms", [1_800_000_000_000, 1_800_000_000_123, 1_800_000_000_999])
def test_expiry_format_stable_regardless_of_ms(ms):
    assert cli._expiry_iso(ms) == "2027-01-15T08:00:00Z"


def test_renew_mirrors_default_profile_credentials(tmp_path, monkeypatch):
    code, aws_mgr = _run_renew(
        tmp_path,
        {"alpha": CREDS, "beta": CREDS},
        monkeypatch,
        default_profile="alpha",
    )
    assert code == ExitCode.SUCCESS
    creds = aws_mgr.read_credentials()
    assert creds.get("default", "aws_access_key_id") == "ASIAEXAMPLE"
    assert creds.get("default", "x_keyfob_default_source") == "alpha"
