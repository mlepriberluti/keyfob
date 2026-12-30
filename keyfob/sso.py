import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import webbrowser
from datetime import datetime, timedelta, timezone
from functools import cache
from pathlib import Path

import boto3
from botocore import UNSIGNED
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

from . import paths
from .errors import ExitCode, KeyfobError
from .logger import log

#: How close to expiry a token may get before renew() refreshes it pre-emptively.
REFRESH_WINDOW_SECONDS = 900

#: CreateToken errors indicating the refresh token itself cannot recover.
_UNRECOVERABLE_REFRESH_ERRORS = frozenset(
    {
        "InvalidGrantException",
        "UnauthorizedClientException",
        "ExpiredTokenException",
        "InvalidClientException",
    }
)

_DEVICE_GRANT = "urn:ietf:params:oauth:grant-type:device_code"
_REGISTRATION_SCOPES = ("sso:account:access",)
_CLIENT_NAME = "keyfob"

_DEFAULT_POLL_INTERVAL = 5
_SLOW_DOWN_INCREMENT = 5
_MAX_LOGIN_WAIT_SECONDS = 600


def _parse_aws_timestamp(value) -> datetime | None:
    """Parse timestamps written into AWS SSO token cache files."""
    if not isinstance(value, str) or not value.strip():
        return None
    normalised = value.strip().replace("Z", "+00:00")
    if normalised.endswith(" UTC"):
        normalised = normalised[:-4] + "+00:00"
    try:
        parsed = datetime.fromisoformat(normalised)
    except (ValueError, TypeError):
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)
    return parsed


def _format_aws_timestamp(value: datetime) -> str:
    """``2026-08-05T15:11:06Z`` — matching botocore's SSO cache serialisation."""
    return value.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


_AWS_CLI_V2_PATHS = (
    r"C:\Program Files\Amazon\AWSCLIV2\aws.exe",
    r"C:\Program Files (x86)\Amazon\AWSCLIV2\aws.exe",
    "/usr/local/bin/aws",
    "/opt/homebrew/bin/aws",
    "/usr/bin/aws",
)


@cache
def aws_cli_banner(path: str) -> str | None:
    """First line of ``aws --version``, or None when it will not run."""
    try:
        result = subprocess.run(
            [path, "--version"], capture_output=True, text=True, timeout=10
        )
    except (OSError, subprocess.SubprocessError):
        return None
    lines = (result.stdout + result.stderr).strip().splitlines()
    return lines[0].strip() if lines else None


def _is_v2(banner: str | None) -> bool:
    return banner is not None and "aws-cli/2" in banner


def _v2_candidates():
    seen = set()
    venv_prefix = (
        os.path.normcase(os.path.abspath(sys.prefix))
        if sys.prefix != sys.base_prefix
        else None
    )

    def offer(path):
        if not path:
            return None
        key = os.path.normcase(os.path.abspath(path))
        if key in seen:
            return None
        seen.add(key)
        return path if os.path.exists(path) else None

    override = offer(os.environ.get("AWS_CLI_V2"))
    if override:
        yield override

    for path in _AWS_CLI_V2_PATHS:
        found = offer(path)
        if found:
            yield found

    for entry in os.environ.get("PATH", "").split(os.pathsep):
        if not entry.strip():
            continue
        if venv_prefix and os.path.normcase(os.path.abspath(entry)).startswith(
            venv_prefix
        ):
            continue
        found = offer(shutil.which("aws", path=entry))
        if found:
            yield found


def find_aws_cli_v2() -> str | None:
    """Path to AWS CLI v2 if present (advisory only; keyfob does not require it)."""
    for candidate in _v2_candidates():
        if _is_v2(aws_cli_banner(candidate)):
            return candidate
    return None


def find_shadowing_cli() -> str | None:
    """First ``aws`` on PATH if it is not v2 (e.g. a pip-installed v1 shim)."""
    first = shutil.which("aws")
    if first and not _is_v2(aws_cli_banner(first)):
        return first
    return None


class SSOSession:
    def __init__(
        self,
        start_url: str,
        region: str,
        session_name: str | None = None,
        verify: str | bool | None = None,
    ):
        self.start_url = start_url
        self.region = region
        self.session_name = session_name or None
        self.verify = verify
        self.sso_cache_dir = paths.sso_cache_dir()

    def get_token_hash(self) -> str:
        """sha1 of the session name, or of the start URL in the legacy layout."""
        key = self.session_name or self.start_url
        return hashlib.sha1(key.encode("utf-8")).hexdigest()

    def get_token_path(self) -> Path:
        return self.sso_cache_dir / f"{self.get_token_hash()}.json"

    def read_token(self) -> dict | None:
        path = self.get_token_path()
        if not path.exists():
            return None
        try:
            with open(path) as f:
                data = json.load(f)
        except (OSError, json.JSONDecodeError) as e:
            log.warning("Failed to read SSO cache at %s: %s", path, e)
            return None
        return data if isinstance(data, dict) else None

    def get_token_expiry(self) -> str | None:
        data = self.read_token()
        return data.get("expiresAt") if data else None

    def seconds_until_expiry(self) -> float | None:
        expires_at = _parse_aws_timestamp(self.get_token_expiry())
        if expires_at is None:
            return None
        return (expires_at - datetime.now(timezone.utc)).total_seconds()

    def is_token_valid(self) -> bool:
        expires_at_str = self.get_token_expiry()
        if not expires_at_str:
            return False

        expires_at = _parse_aws_timestamp(expires_at_str)
        if expires_at is None:
            log.warning("Unparseable SSO token expiry %r", expires_at_str)
            return False
        return expires_at > datetime.now(timezone.utc)

    def can_refresh(self) -> bool:
        """Whether the cached token holds refresh ingredients and a live registration."""
        data = self.read_token()
        if not data:
            return False
        if not all(data.get(k) for k in ("refreshToken", "clientId", "clientSecret")):
            return False

        registration_expiry = _parse_aws_timestamp(data.get("registrationExpiresAt"))
        if registration_expiry is not None:
            return registration_expiry > datetime.now(timezone.utc)
        return True

    def get_oidc_client(self):
        kwargs: dict = {
            "region_name": self.region,
            "config": Config(
                signature_version=UNSIGNED,
                retries={"max_attempts": 3, "mode": "standard"},
            ),
        }
        if self.verify is not None:
            kwargs["verify"] = self.verify
        return boto3.client("sso-oidc", **kwargs)

    def refresh(self) -> bool:
        """Exchange the cached refresh token for a fresh access token."""
        data = self.read_token()
        if not data or not self.can_refresh():
            return False

        try:
            response = self.get_oidc_client().create_token(
                clientId=data["clientId"],
                clientSecret=data["clientSecret"],
                grantType="refresh_token",
                refreshToken=data["refreshToken"],
            )
        except ClientError as e:
            code = e.response.get("Error", {}).get("Code", "")
            if code in _UNRECOVERABLE_REFRESH_ERRORS:
                log.info(
                    "SSO token could not be refreshed (%s); a browser sign-in is required.",
                    code,
                )
            else:
                log.warning("SSO token refresh failed: %s", e)
            return False
        except BotoCoreError as e:
            log.warning("SSO token refresh failed: %s", e)
            return False

        access_token = response.get("accessToken")
        expires_in = response.get("expiresIn")
        if not access_token or not expires_in:
            log.warning("SSO token refresh returned no usable token.")
            return False

        updated = dict(data)
        updated["accessToken"] = access_token
        updated["expiresAt"] = _format_aws_timestamp(
            datetime.now(timezone.utc) + timedelta(seconds=int(expires_in))
        )
        if response.get("refreshToken"):
            updated["refreshToken"] = response["refreshToken"]

        self._write_token(updated)
        log.info(
            "Refreshed the SSO session token without a browser sign-in (valid until %s).",
            updated["expiresAt"],
        )
        return True

    def _write_token(self, data: dict):
        from .awsfiles import atomic_write

        atomic_write(
            self.get_token_path(),
            lambda f: json.dump(data, f),
            0o600,
            secure_dir=True,
        )

    def ensure_fresh(self, lead_seconds: int = REFRESH_WINDOW_SECONDS) -> bool:
        """Refresh the token if expired or within ``lead_seconds`` of expiry."""
        remaining = self.seconds_until_expiry()
        if remaining is not None and remaining > lead_seconds:
            return False
        if not self.can_refresh():
            return False
        return self.refresh()

    def get_sso_client(self):
        kwargs: dict = {
            "region_name": self.region,
            "config": Config(
                signature_version=UNSIGNED,
                retries={"max_attempts": 5, "mode": "adaptive"},
                max_pool_connections=10,
            ),
        }
        if self.verify is not None:
            kwargs["verify"] = self.verify
        return boto3.client("sso", **kwargs)

    def logout(self) -> None:
        """Best-effort server-side token invalidation."""
        data = self.read_token()
        access_token = (data or {}).get("accessToken")
        if not access_token:
            return
        try:
            self.get_sso_client().logout(accessToken=access_token)
        except ClientError as e:
            code = e.response.get("Error", {}).get("Code", "")
            if code in ("UnauthorizedException", "AccessDeniedException"):
                log.debug("SSO session was already invalid server-side (%s).", code)
                return
            raise

    def register_client(self, oidc) -> dict:
        return oidc.register_client(
            clientName=_CLIENT_NAME,
            clientType="public",
            scopes=list(_REGISTRATION_SCOPES),
            grantTypes=[_DEVICE_GRANT, "refresh_token"],
        )

    def _poll_for_token(self, oidc, registration: dict, auth: dict) -> dict | None:
        interval = auth.get("interval") or _DEFAULT_POLL_INTERVAL
        window = min(
            auth.get("expiresIn") or _MAX_LOGIN_WAIT_SECONDS, _MAX_LOGIN_WAIT_SECONDS
        )
        deadline = time.monotonic() + window

        while True:
            time.sleep(interval)
            try:
                return oidc.create_token(
                    clientId=registration["clientId"],
                    clientSecret=registration["clientSecret"],
                    grantType=_DEVICE_GRANT,
                    deviceCode=auth["deviceCode"],
                )
            except ClientError as e:
                code = e.response.get("Error", {}).get("Code", "")
                if code == "AuthorizationPendingException":
                    pass
                elif code == "SlowDownException":
                    interval += _SLOW_DOWN_INCREMENT
                elif code == "ExpiredTokenException":
                    log.error("The sign-in window expired before it was confirmed.")
                    return None
                elif code == "AccessDeniedException":
                    log.error("The sign-in request was denied.")
                    return None
                else:
                    raise KeyfobError(f"SSO login failed: {e}", ExitCode.FAILURE) from e
            except BotoCoreError as e:
                raise KeyfobError(f"SSO login failed: {e}", ExitCode.FAILURE) from e

            if time.monotonic() >= deadline:
                log.error(
                    "Timed out after %ds waiting for the browser sign-in to complete.",
                    int(window),
                )
                return None

    def _build_cache_entry(self, registration: dict, token: dict) -> dict:
        now = datetime.now(timezone.utc)
        entry = {
            "startUrl": self.start_url,
            "region": self.region,
            "accessToken": token["accessToken"],
            "expiresAt": _format_aws_timestamp(
                now + timedelta(seconds=int(token["expiresIn"]))
            ),
            "clientId": registration["clientId"],
            "clientSecret": registration["clientSecret"],
        }
        secret_expiry = registration.get("clientSecretExpiresAt")
        if secret_expiry:
            entry["registrationExpiresAt"] = _format_aws_timestamp(
                datetime.fromtimestamp(int(secret_expiry), tz=timezone.utc)
            )
        if token.get("refreshToken"):
            entry["refreshToken"] = token["refreshToken"]
        return entry

    def sso_login(
        self, profile_name: str | None = None, open_browser: bool = True
    ) -> bool:
        """Sign in with the OIDC device-authorization flow (no aws CLI required)."""
        via = f" via profile {profile_name}" if profile_name else ""
        log.info("Initiating SSO login for %s%s...", self.start_url, via)

        oidc = self.get_oidc_client()
        try:
            registration = self.register_client(oidc)
            auth = oidc.start_device_authorization(
                clientId=registration["clientId"],
                clientSecret=registration["clientSecret"],
                startUrl=self.start_url,
            )
        except (BotoCoreError, ClientError) as e:
            raise KeyfobError(f"SSO login failed: {e}", ExitCode.FAILURE) from e

        url = auth.get("verificationUriComplete") or auth.get("verificationUri")
        log.info("Confirm the sign-in at: %s", url)
        if auth.get("userCode"):
            log.info("Verification code: %s", auth["userCode"])
        if open_browser and url:
            try:
                webbrowser.open(url)
            except Exception as e:  # noqa: BLE001
                log.debug("Could not open a browser (%s); use the URL above.", e)

        token = self._poll_for_token(oidc, registration, auth)
        if token is None:
            return False

        entry = self._build_cache_entry(registration, token)
        self._write_token(entry)
        log.info("Signed in. SSO session valid until %s.", entry["expiresAt"])
        return True
