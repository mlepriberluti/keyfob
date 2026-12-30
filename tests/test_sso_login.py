"""Interactive OIDC device-authorization login and logout tests."""

import json
import logging
import os
import stat

import pytest
from botocore.exceptions import ClientError

from keyfob.errors import ExitCode, KeyfobError
from keyfob.sso import (
    _DEVICE_GRANT,
    SSOSession,
    _parse_aws_timestamp,
    find_aws_cli_v2,
)

START_URL = "https://example.awsapps.com/start"
FAR_FUTURE_EPOCH = 4102444800

GOOD_TOKEN = {
    "accessToken": "fresh-access-token",
    "refreshToken": "fresh-refresh-token",
    "expiresIn": 28800,
    "tokenType": "Bearer",
}


def _client_error(code: str) -> ClientError:
    return ClientError({"Error": {"Code": code, "Message": code}}, "CreateToken")


class _StubOIDC:
    def __init__(self, create_token_script, secret_expires_at=FAR_FUTURE_EPOCH):
        self._script = list(create_token_script)
        self._secret_expires_at = secret_expires_at
        self.register_calls = []
        self.authorize_calls = []
        self.token_calls = []

    def register_client(self, **kwargs):
        self.register_calls.append(kwargs)
        return {
            "clientId": "cid",
            "clientSecret": "csecret",
            "clientSecretExpiresAt": self._secret_expires_at,
        }

    def start_device_authorization(self, **kwargs):
        self.authorize_calls.append(kwargs)
        return {
            "deviceCode": "dcode",
            "userCode": "WXYZ-1234",
            "verificationUri": "https://example.awsapps.com/start/device",
            "verificationUriComplete": "https://example.awsapps.com/start/device?user_code=WXYZ-1234",
            "expiresIn": 600,
            "interval": 1,
        }

    def create_token(self, **kwargs):
        self.token_calls.append(kwargs)
        step = self._script.pop(0)
        if isinstance(step, Exception):
            raise step
        return step


@pytest.fixture
def session():
    return SSOSession(START_URL, "eu-west-1", "keyfob")


@pytest.fixture(autouse=True)
def sleeps(monkeypatch):
    recorded = []
    monkeypatch.setattr("keyfob.sso.time.sleep", recorded.append)
    return recorded


@pytest.fixture(autouse=True)
def opened(monkeypatch):
    urls = []
    monkeypatch.setattr("keyfob.sso.webbrowser.open", urls.append)
    return urls


def _install(monkeypatch, session, stub):
    monkeypatch.setattr(session, "get_oidc_client", lambda: stub)
    return stub


def test_login_writes_botocore_compatible_token(session, monkeypatch):
    _install(monkeypatch, session, _StubOIDC([GOOD_TOKEN]))

    assert session.sso_login("alpha") is True

    stored = json.loads(session.get_token_path().read_text())
    assert stored["startUrl"] == START_URL
    assert stored["region"] == "eu-west-1"
    assert stored["accessToken"] == "fresh-access-token"
    assert stored["refreshToken"] == "fresh-refresh-token"
    assert stored["clientId"] == "cid"
    assert stored["clientSecret"] == "csecret"
    assert _parse_aws_timestamp(stored["registrationExpiresAt"]) is not None
    assert session.is_token_valid() is True
    assert session.can_refresh() is True


def test_registration_requests_refresh_scope(session, monkeypatch):
    stub = _install(monkeypatch, session, _StubOIDC([GOOD_TOKEN]))
    session.sso_login()

    (registration,) = stub.register_calls
    assert registration["scopes"] == ["sso:account:access"]
    assert set(registration["grantTypes"]) == {_DEVICE_GRANT, "refresh_token"}
    assert registration["clientType"] == "public"


def test_login_caches_under_session_name(session, monkeypatch, fake_home):
    import hashlib

    _install(monkeypatch, session, _StubOIDC([GOOD_TOKEN]))
    session.sso_login()

    digest = hashlib.sha1(b"keyfob").hexdigest()
    assert session.get_token_path() == fake_home / ".aws" / "sso" / "cache" / f"{digest}.json"
    assert session.get_token_path().exists()


def test_token_without_refresh_omits_field(session, monkeypatch):
    _install(monkeypatch, session, _StubOIDC([{"accessToken": "a", "expiresIn": 3600}]))

    assert session.sso_login() is True
    assert "refreshToken" not in json.loads(session.get_token_path().read_text())
    assert session.can_refresh() is False


@pytest.mark.skipif(os.name == "nt", reason="POSIX permission bits only")
def test_written_token_not_readable_by_others(session, monkeypatch):
    _install(monkeypatch, session, _StubOIDC([GOOD_TOKEN]))
    session.sso_login()
    mode = stat.S_IMODE(session.get_token_path().stat().st_mode)
    assert mode & 0o077 == 0


def test_authorization_pending_polled_through(session, monkeypatch):
    stub = _install(
        monkeypatch,
        session,
        _StubOIDC(
            [
                _client_error("AuthorizationPendingException"),
                _client_error("AuthorizationPendingException"),
                GOOD_TOKEN,
            ]
        ),
    )
    assert session.sso_login() is True
    assert len(stub.token_calls) == 3


def test_slow_down_backs_off(session, monkeypatch, sleeps):
    _install(
        monkeypatch,
        session,
        _StubOIDC([_client_error("SlowDownException"), GOOD_TOKEN]),
    )
    assert session.sso_login() is True
    assert sleeps == [1, 6]


def test_expired_and_denied_device_code_fail_cleanly(session, monkeypatch):
    _install(monkeypatch, session, _StubOIDC([_client_error("ExpiredTokenException")]))
    assert session.sso_login() is False
    assert not session.get_token_path().exists()

    _install(monkeypatch, session, _StubOIDC([_client_error("AccessDeniedException")]))
    assert session.sso_login() is False
    assert not session.get_token_path().exists()


def test_unexpected_error_raises(session, monkeypatch):
    _install(monkeypatch, session, _StubOIDC([_client_error("InternalServerException")]))
    with pytest.raises(KeyfobError) as excinfo:
        session.sso_login()
    assert excinfo.value.code == ExitCode.FAILURE


def test_browser_and_logging_behaviour(session, monkeypatch, opened, caplog):
    _install(monkeypatch, session, _StubOIDC([GOOD_TOKEN]))
    with caplog.at_level(logging.INFO, logger="keyfob"):
        session.sso_login()

    assert opened == ["https://example.awsapps.com/start/device?user_code=WXYZ-1234"]
    logged = "\n".join(record.getMessage() for record in caplog.records)
    assert "WXYZ-1234" in logged


def test_headless_browser_failure_does_not_abort(session, monkeypatch):
    def _explode(_url):
        raise RuntimeError("no display")

    monkeypatch.setattr("keyfob.sso.webbrowser.open", _explode)
    _install(monkeypatch, session, _StubOIDC([GOOD_TOKEN]))
    assert session.sso_login() is True


class _StubSSO:
    def __init__(self, error=None):
        self._error = error
        self.calls = []

    def logout(self, **kwargs):
        self.calls.append(kwargs)
        if self._error:
            raise self._error


def test_logout_behaviour(session, write_sso_token, monkeypatch):
    stub = _StubSSO()
    monkeypatch.setattr(session, "get_sso_client", lambda: stub)
    session.logout()
    assert stub.calls == []

    write_sso_token(expires_at="2099-01-01T00:00:00Z")
    session.logout()
    assert stub.calls == [{"accessToken": "test-token"}]

    err = ClientError({"Error": {"Code": "UnauthorizedException"}}, "Logout")
    monkeypatch.setattr(session, "get_sso_client", lambda: _StubSSO(err))
    session.logout()


def test_find_aws_cli_v2_skips_v1_shim(monkeypatch):
    banners = {
        "/venv/bin/aws": "aws-cli/1.46.0 Python/3.13.12",
        "/opt/aws/aws": "aws-cli/2.36.24 Python/3.14.6",
    }
    monkeypatch.setattr("keyfob.sso._v2_candidates", lambda: iter(banners))
    monkeypatch.setattr("keyfob.sso.aws_cli_banner", banners.get)
    assert find_aws_cli_v2() == "/opt/aws/aws"
