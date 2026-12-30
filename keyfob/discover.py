"""AWS IAM Identity Center account and role auto-discovery.

Uses the cached (or freshly signed-in) SSO access token to list every AWS
account and assumable role via ``sso:ListAccounts`` and ``sso:ListAccountRoles``
so users do not have to copy 12-digit account IDs into ``accounts.yaml`` by hand.
"""

import json
import re

from botocore.exceptions import BotoCoreError, ClientError

from .errors import ExitCode, KeyfobError
from .logger import log
from .sso import SSOSession


def slugify(text: str, fallback: str = "account") -> str:
    """Turn an AWS account or role display name into a clean AWS CLI profile slug."""
    cleaned = re.sub(r"[^a-z0-9]+", "-", text.strip().lower()).strip("-")
    if not cleaned or not cleaned[0].isalnum():
        cleaned = fallback
    return cleaned[:64]


def suggest_profile_name(
    account_name: str,
    account_id: str,
    role_name: str,
    include_role: bool = False,
) -> str:
    """Build a readable, valid profile name from an account and role."""
    base = slugify(account_name, fallback=f"acct-{account_id[-4:]}")
    if not include_role:
        return base[:64]
    role_slug = slugify(role_name, fallback="role")
    combined = f"{base}-{role_slug}"
    return combined[:64].rstrip("-")


def _list_all_accounts(sso_client, access_token: str) -> list[dict]:
    accounts: list[dict] = []
    next_token: str | None = None
    while True:
        kwargs: dict = {"accessToken": access_token}
        if next_token:
            kwargs["nextToken"] = next_token
        resp = sso_client.list_accounts(**kwargs)
        accounts.extend(resp.get("accountList", []))
        next_token = resp.get("nextToken")
        if not next_token:
            break
    return accounts


def _list_account_roles(sso_client, access_token: str, account_id: str) -> list[str]:
    roles: list[str] = []
    next_token: str | None = None
    while True:
        kwargs: dict = {"accessToken": access_token, "accountId": account_id}
        if next_token:
            kwargs["nextToken"] = next_token
        resp = sso_client.list_account_roles(**kwargs)
        for item in resp.get("roleList", []):
            role_name = item.get("roleName")
            if role_name:
                roles.append(role_name)
        next_token = resp.get("nextToken")
        if not next_token:
            break
    return sorted(set(roles))


def discover_accounts(sso: SSOSession, non_interactive: bool = False) -> list[dict]:
    """Authenticate if needed and return all accessible accounts with roles."""
    sso.ensure_fresh()

    if not sso.is_token_valid():
        if non_interactive:
            raise KeyfobError(
                "SSO session expired or missing; run without --non-interactive to sign in.",
                ExitCode.SSO_LOGIN_REQUIRED,
            )
        if not sso.sso_login():
            raise KeyfobError("SSO login failed.", ExitCode.SSO_LOGIN_REQUIRED)

    token_data = sso.read_token()
    access_token = (token_data or {}).get("accessToken")
    if not access_token:
        raise KeyfobError("SSO token cache has no access token.", ExitCode.SSO_LOGIN_REQUIRED)

    sso_client = sso.get_sso_client()
    try:
        raw_accounts = _list_all_accounts(sso_client, access_token)
    except (BotoCoreError, ClientError) as e:
        raise KeyfobError(f"Failed to list AWS SSO accounts: {e}", ExitCode.FAILURE) from e

    raw_accounts.sort(key=lambda a: (a.get("accountName") or a.get("accountId", "")).lower())

    used_names: set[str] = set()
    discovered: list[dict] = []

    for acct in raw_accounts:
        account_id = str(acct.get("accountId", "")).strip()
        if not account_id:
            continue
        account_name = str(acct.get("accountName") or account_id).strip()
        email = str(acct.get("emailAddress") or "").strip()

        try:
            role_names = _list_account_roles(sso_client, access_token, account_id)
        except (BotoCoreError, ClientError) as e:
            log.warning("Could not list roles for %s (%s): %s", account_name, account_id, e)
            role_names = []

        include_role = len(role_names) > 1
        role_entries: list[dict] = []
        for role_name in role_names:
            candidate = suggest_profile_name(
                account_name, account_id, role_name, include_role=include_role
            )
            unique = candidate
            suffix = 2
            while unique in used_names:
                tail = f"-{suffix}"
                unique = f"{candidate[: 64 - len(tail)]}{tail}"
                suffix += 1
            used_names.add(unique)
            role_entries.append(
                {
                    "role_name": role_name,
                    "suggested_profile": unique,
                }
            )

        discovered.append(
            {
                "account_id": account_id,
                "account_name": account_name,
                "email_address": email,
                "roles": role_entries,
            }
        )

    return discovered


def emit_discovery_result(
    sso: SSOSession,
    accounts: list[dict],
    as_json: bool = False,
) -> None:
    if as_json:
        payload = {
            "sso_start_url": sso.start_url,
            "sso_region": sso.region,
            "sso_session_name": sso.session_name or "keyfob",
            "accounts": accounts,
        }
        print(json.dumps(payload, indent=2))
        return

    if not accounts:
        log.info("No AWS accounts found for %s (%s).", sso.start_url, sso.region)
        return

    log.info("Discovered %d account(s) for %s:", len(accounts), sso.start_url)
    for acct in accounts:
        roles_desc = ", ".join(
            f"{r['role_name']} -> {r['suggested_profile']}" for r in acct["roles"]
        )
        log.info("  %s (%s): %s", acct["account_name"], acct["account_id"], roles_desc or "(no roles)")
