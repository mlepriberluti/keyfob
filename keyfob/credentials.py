import concurrent.futures
import json
import threading
from datetime import datetime, timezone

from botocore.exceptions import BotoCoreError, ClientError

from .errors import ExitCode, KeyfobError
from .logger import log
from .sso import SSOSession


def _aws_error_message(exc: Exception) -> str:
    if isinstance(exc, ClientError):
        error = exc.response.get("Error", {})
        code = error.get("Code", "ClientError")
        return f"{code}: {error.get('Message', str(exc))}"
    return f"{type(exc).__name__}: {exc}"


def fetch_role_credentials(sso_client, access_token: str, account_id: str, role_name: str):
    """Fetch one profile's credentials, raising on failure."""
    response = sso_client.get_role_credentials(
        roleName=role_name,
        accountId=account_id,
        accessToken=access_token,
    )
    return response["roleCredentials"]


class CredentialsManager:
    def __init__(self, sso: SSOSession):
        self.sso = sso

    def get_access_token(self) -> str:
        path = self.sso.get_token_path()
        if not path.exists():
            raise KeyfobError("SSO token missing. Login required.", ExitCode.SSO_LOGIN_REQUIRED)

        try:
            with open(path) as f:
                data = json.load(f)
        except (OSError, json.JSONDecodeError) as e:
            raise KeyfobError(
                f"SSO token cache is unreadable ({e}). Login required.",
                ExitCode.SSO_LOGIN_REQUIRED,
            ) from e

        token = data.get("accessToken")
        if not token:
            raise KeyfobError(
                "SSO token cache has no access token. Login required.",
                ExitCode.SSO_LOGIN_REQUIRED,
            )
        return token

    def fetch_all(self, profiles: list) -> tuple[dict, dict]:
        """Fetch credentials for every profile using one client per worker thread."""
        if not self.sso.is_token_valid():
            raise KeyfobError("SSO token is expired or missing. Please login.", ExitCode.SSO_LOGIN_REQUIRED)

        token = self.get_access_token()
        thread_state = threading.local()

        def client_for_this_thread():
            client = getattr(thread_state, "sso_client", None)
            if client is None:
                client = self.sso.get_sso_client()
                thread_state.sso_client = client
            return client

        def fetch(account_id: str, role_name: str):
            return fetch_role_credentials(
                client_for_this_thread(), token, account_id, role_name
            )

        results: dict = {}
        errors: dict = {}
        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as executor:
            future_to_profile = {
                executor.submit(
                    fetch,
                    str(p["account_id"]),
                    p["role_name"],
                ): p["profile"]
                for p in profiles
            }

            for future in concurrent.futures.as_completed(future_to_profile):
                profile_name = future_to_profile[future]
                try:
                    results[profile_name] = future.result()
                except (BotoCoreError, ClientError) as e:
                    errors[profile_name] = _aws_error_message(e)
                    log.error("Failed to renew %s: %s", profile_name, errors[profile_name])
                except Exception as e:  # noqa: BLE001
                    errors[profile_name] = str(e)
                    log.error("Failed to renew %s: %s", profile_name, e)

        return results, errors

    def print_credential_process(self, account_id: str, role_name: str):
        if not self.sso.is_token_valid():
            raise KeyfobError("SSO token expired.", ExitCode.SSO_LOGIN_REQUIRED)

        token = self.get_access_token()
        sso_client = self.sso.get_sso_client()
        creds = fetch_role_credentials(sso_client, token, account_id, role_name)
        if not creds:
            raise KeyfobError("Failed to fetch credentials.", ExitCode.FAILURE)

        output = {
            "Version": 1,
            "AccessKeyId": creds["accessKeyId"],
            "SecretAccessKey": creds["secretAccessKey"],
            "SessionToken": creds["sessionToken"],
            "Expiration": datetime.fromtimestamp(
                creds["expiration"] / 1000, tz=timezone.utc
            ).replace(microsecond=0).isoformat().replace("+00:00", "Z"),
        }
        print(json.dumps(output))
