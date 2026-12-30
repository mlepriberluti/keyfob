"""AWS IAM Identity Center account and role auto-discovery with local caching.

Uses the cached (or freshly signed-in) SSO access token to list every AWS
account and assumable role via ``sso:ListAccounts`` and ``sso:ListAccountRoles``
and caches the result locally (default 24h) so adding a single profile does not
require re-querying dozens of AWS accounts every time.
"""

import json
import re
from datetime import datetime, timezone

from botocore.exceptions import BotoCoreError, ClientError

from . import paths
from .errors import ExitCode, KeyfobError
from .logger import log
from .sso import SSOSession

#: Default lifetime of the local account/role discovery cache (24 hours).
DEFAULT_DISCOVERY_CACHE_TTL_SECONDS = 86_400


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


def _cache_key(start_url: str, region: str) -> str:
    return f"{start_url.rstrip('/')}|{region.strip()}"


def read_discovery_cache(
    start_url: str,
    region: str,
    ttl_seconds: int = DEFAULT_DISCOVERY_CACHE_TTL_SECONDS,
) -> tuple[list[dict], str] | None:
    """Return ``(accounts, cached_at_iso)`` if a fresh matching cache entry exists."""
    if ttl_seconds <= 0:
        return None
    cache_path = paths.discovery_cache_file()
    if not cache_path.exists():
        return None
    try:
        payload = json.loads(cache_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None

    if not isinstance(payload, dict):
        return None

    # Support both v2 multi-tenant cache (`tenants: {key: entry}`) and legacy v1 flat cache.
    entry: dict | None = None
    tenants_map = payload.get("tenants")
    if isinstance(tenants_map, dict):
        candidate = tenants_map.get(_cache_key(start_url, region))
        if isinstance(candidate, dict):
            entry = candidate
    elif payload.get("sso_start_url") == start_url and payload.get("sso_region") == region:
        entry = payload

    if entry is None:
        return None

    cached_at_str = entry.get("cached_at")
    accounts = entry.get("accounts")
    if not isinstance(cached_at_str, str) or not isinstance(accounts, list):
        return None

    try:
        cached_at = datetime.fromisoformat(cached_at_str.replace("Z", "+00:00"))
        if cached_at.tzinfo is None:
            cached_at = cached_at.replace(tzinfo=timezone.utc)
    except ValueError:
        return None

    age = (datetime.now(timezone.utc) - cached_at).total_seconds()
    if age < 0 or age > ttl_seconds:
        return None
    return accounts, cached_at_str


def write_discovery_cache(start_url: str, region: str, accounts: list[dict]) -> str:
    """Persist discovered accounts per tenant atomically at 0600 and return ``cached_at``."""
    from .awsfiles import atomic_write

    cached_at = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    cache_path = paths.discovery_cache_file()
    tenants_map: dict[str, dict] = {}
    if cache_path.exists():
        try:
            existing = json.loads(cache_path.read_text(encoding="utf-8"))
            if isinstance(existing, dict):
                if isinstance(existing.get("tenants"), dict):
                    tenants_map = dict(existing["tenants"])
                elif existing.get("sso_start_url") and existing.get("sso_region"):
                    old_key = _cache_key(existing["sso_start_url"], existing["sso_region"])
                    tenants_map[old_key] = existing
        except (OSError, json.JSONDecodeError):
            tenants_map = {}

    tenants_map[_cache_key(start_url, region)] = {
        "sso_start_url": start_url,
        "sso_region": region,
        "cached_at": cached_at,
        "accounts": accounts,
    }
    payload = {"version": 2, "tenants": tenants_map}
    atomic_write(
        cache_path,
        lambda f: json.dump(payload, f, indent=2),
        mode=0o600,
        secure_dir=True,
    )
    return cached_at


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


def discover_accounts_cached(
    sso: SSOSession,
    non_interactive: bool = False,
    refresh: bool = False,
    cache_ttl_seconds: int = DEFAULT_DISCOVERY_CACHE_TTL_SECONDS,
) -> tuple[list[dict], bool, str]:
    """Return ``(accounts, from_cache, cached_at_iso)`` using local cache when fresh."""
    if not refresh:
        cached = read_discovery_cache(sso.start_url, sso.region, ttl_seconds=cache_ttl_seconds)
        if cached is not None:
            accounts, cached_at = cached
            log.info(
                "Using cached AWS SSO discovery (%d account(s), cached at %s).",
                len(accounts),
                cached_at,
            )
            return accounts, True, cached_at

    accounts = discover_accounts(sso, non_interactive=non_interactive)
    try:
        cached_at = write_discovery_cache(sso.start_url, sso.region, accounts)
    except OSError as e:
        log.warning("Could not write discovery cache: %s", e)
        cached_at = datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")
    return accounts, False, cached_at


def emit_discovery_result(
    sso: SSOSession,
    accounts: list[dict],
    as_json: bool = False,
    cached: bool = False,
    cached_at: str | None = None,
) -> None:
    if as_json:
        payload = {
            "sso_start_url": sso.start_url,
            "sso_region": sso.region,
            "sso_session_name": sso.session_name or "keyfob",
            "cached": cached,
            "cached_at": cached_at,
            "accounts": accounts,
        }
        print(json.dumps(payload, indent=2))
        return

    if not accounts:
        log.info("No AWS accounts found for %s (%s).", sso.start_url, sso.region)
        return

    suffix = f" (cached at {cached_at})" if cached and cached_at else ""
    log.info("Discovered %d account(s) for %s%s:", len(accounts), sso.start_url, suffix)
    for acct in accounts:
        roles_desc = ", ".join(
            f"{r['role_name']} -> {r['suggested_profile']}" for r in acct["roles"]
        )
        log.info("  %s (%s): %s", acct["account_name"], acct["account_id"], roles_desc or "(no roles)")
