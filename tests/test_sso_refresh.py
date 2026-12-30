"""Unattended SSO refresh-token tests."""

import json
import stat
from datetime import datetime, timedelta, timezone

import pytest
from botocore.exceptions import ClientError, EndpointConnectionError

from keyfob.sso import (
    REFRESH_WINDOW_SECONDS,
    SSOSession,
    _format_aws_timestamp,
    _parse_aws_timestamp,
)

START_URL = "https://example.awsapps.com/start"


def _stamp(delta_seconds: int) -> str:
    return _format_aws_timestamp(
        datetime.now(timezone.utc) + timedelta(seconds=delta_seconds)
    )


@pytest.fixture
def session():
    return SSOSession(START_URL, "eu-west-1", "keyfob")


class _StubOIDC:
    def __init__(self, response=None, error=None):
        self._response = response
        self._error = error
        self.calls = []

    def create_token(self, **kwargs):
        self.calls.append(kwargs)
        if self._error:
            raise self._error
        return self._response


def _install(monkeypatch, session, stub):
    monkeypatch.setattr(session, "get_oidc_client", lambda: stub)
    return stub


def test_token_cached_under_session_name():
    import hashlib

    session = SSOSession(START_URL, "eu-west-1", "keyfob")
    assert session.get_token_hash() == hashlib.sha1(b"keyfob").hexdigest()


def test_legacy_layout_keys_on_start_url():
    import hashlib

    session = SSOSession(START_URL, "eu-west-1", None)
    assert session.get_token_hash() == hashlib.sha1(START_URL.encode()).hexdigest()


def test_can_refresh_cases(session, write_sso_token):
    assert session.can_refresh() is False

    write_sso_token(expires_at=_stamp(3600))
    assert session.can_refresh() is False

    write_sso_token(expires_at=_stamp(-3600), refreshable=True)
    assert session.is_token_valid() is False
    assert session.can_refresh() is True

    write_sso_token(
        expires_at=_stamp(-3600),
        refreshable=True,
        registration_expires_at=_stamp(-86400),
    )
    assert session.can_refresh() is False


def test_refresh_writes_new_access_token_and_preserves_refresh(session, write_sso_token, monkeypatch):
    write_sso_token(expires_at=_stamp(-60), refreshable=True)
    stub = _install(
        monkeypatch,
        session,
        _StubOIDC({"accessToken": "fresh-token", "expiresIn": 3600, "tokenType": "Bearer"}),
    )

    assert session.refresh() is True
    stored = json.loads(session.get_token_path().read_text())
    assert stored["accessToken"] == "fresh-token"
    assert stored["refreshToken"] == "test-refresh-token"
    assert session.is_token_valid() is True
    assert _parse_aws_timestamp(stored["expiresAt"]) is not None
    assert stat.S_IMODE(session.get_token_path().stat().st_mode) & 0o077 == 0
    assert len(stub.calls) == 1


def test_refresh_rotates_refresh_token_when_returned(session, write_sso_token, monkeypatch):
    write_sso_token(expires_at=_stamp(-60), refreshable=True)
    _install(
        monkeypatch,
        session,
        _StubOIDC({"accessToken": "fresh", "expiresIn": 3600, "refreshToken": "rotated"}),
    )
    session.refresh()
    assert json.loads(session.get_token_path().read_text())["refreshToken"] == "rotated"


@pytest.mark.parametrize("code", ["InvalidGrantException", "ExpiredTokenException"])
def test_dead_refresh_token_returns_false(session, write_sso_token, monkeypatch, code):
    write_sso_token(expires_at=_stamp(-60), refreshable=True)
    _install(
        monkeypatch,
        session,
        _StubOIDC(error=ClientError({"Error": {"Code": code, "Message": "no"}}, "CreateToken")),
    )
    assert session.refresh() is False


def test_network_failure_leaves_cache_intact(session, write_sso_token, monkeypatch):
    write_sso_token(expires_at=_stamp(-60), refreshable=True)
    _install(
        monkeypatch,
        session,
        _StubOIDC(error=EndpointConnectionError(endpoint_url="https://oidc.eu-west-1.amazonaws.com")),
    )
    assert session.refresh() is False
    assert json.loads(session.get_token_path().read_text())["accessToken"] == "test-token"


def test_ensure_fresh_windows(session, write_sso_token, monkeypatch):
    stub = _StubOIDC({"accessToken": "fresh", "expiresIn": 28800})
    _install(monkeypatch, session, stub)

    write_sso_token(expires_at=_stamp(REFRESH_WINDOW_SECONDS + 3600), refreshable=True)
    assert session.ensure_fresh() is False
    assert stub.calls == []

    write_sso_token(expires_at=_stamp(REFRESH_WINDOW_SECONDS - 60), refreshable=True)
    assert session.ensure_fresh() is True

    write_sso_token(expires_at=_stamp(-7200), refreshable=True)
    assert session.ensure_fresh() is True
    assert session.is_token_valid() is True
