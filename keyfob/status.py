import json

from .awsfiles import AWSFilesManager
from .config import AccountsConfig
from .logger import log
from .sso import SSOSession


def check_status(
    config: AccountsConfig,
    sso: SSOSession,
    aws_mgr: AWSFilesManager,
    json_output: bool = False,
):
    sso_valid = sso.is_token_valid()
    sso_expires_at = sso.get_token_expiry()

    creds = aws_mgr.read_credentials()

    profiles = []
    for p in config.get_profiles(only_enabled=False):
        name = p.get("profile", "")
        enabled = p.get("enabled", True)

        exp_str = None
        if creds.has_section(name) and creds.has_option(name, "x_credentials_expiration"):
            exp_str = creds.get(name, "x_credentials_expiration")

        profiles.append(
            {
                "name": name,
                "account_id": p.get("account_id", ""),
                "role_name": p.get("role_name", ""),
                "enabled": enabled,
                "credentials_expiration": exp_str,
            }
        )

    refreshable = sso.can_refresh()

    result = {
        "sso": {
            "start_url": config.sso_start_url,
            "region": config.sso_region,
            "valid": sso_valid,
            "expires_at": sso_expires_at,
            "session_name": sso.session_name,
            "refreshable": refreshable,
        },
        "default_profile": config.default_profile,
        "profiles": profiles,
    }

    if json_output:
        print(json.dumps(result, indent=2))
    else:
        log.info(
            "SSO Valid: %s (Expires: %s, silent refresh %s)",
            sso_valid,
            sso_expires_at,
            "available" if refreshable else "unavailable",
        )
        for p in profiles:
            status_str = "Enabled" if p["enabled"] else "Disabled"
            log.info(
                "Profile: %s [%s] - Expires: %s",
                p["name"],
                status_str,
                p["credentials_expiration"],
            )
