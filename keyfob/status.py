import json

from .awsfiles import AWSFilesManager
from .config import AccountsConfig
from .logger import log
from .sso import SSOSession


def check_status(
    config: AccountsConfig,
    sso: SSOSession | None,
    aws_mgr: AWSFilesManager,
    json_output: bool = False,
    sso_by_tenant: dict[str, SSOSession] | None = None,
):
    tenants_cfg = config.tenants
    sessions: dict[str, SSOSession] = {}
    if sso_by_tenant:
        sessions.update(sso_by_tenant)
    for t in tenants_cfg:
        if t.name not in sessions:
            if sso is not None and len(tenants_cfg) == 1:
                sessions[t.name] = sso
            else:
                sessions[t.name] = SSOSession(t.sso_start_url, t.sso_region, t.sso_session_name)

    tenant_statuses: list[dict] = []
    for t in tenants_cfg:
        t_sso = sessions[t.name]
        tenant_statuses.append(
            {
                "name": t.name,
                "start_url": t.sso_start_url,
                "region": t.sso_region,
                "session_name": t.sso_session_name,
                "valid": t_sso.is_token_valid(),
                "expires_at": t_sso.get_token_expiry(),
                "refreshable": t_sso.can_refresh(),
                "ca_bundle": t.ca_bundle,
                "ca_bundle_mode": t.ca_bundle_mode,
            }
        )

    primary = tenant_statuses[0]
    creds = aws_mgr.read_credentials()
    default_tenant = config.default_tenant_name

    profiles = []
    for p in config.get_profiles(only_enabled=False):
        name = p.get("profile", "")
        enabled = p.get("enabled", True)
        p_tenant = p.get("tenant") or default_tenant

        exp_str = None
        if creds.has_section(name) and creds.has_option(name, "x_credentials_expiration"):
            exp_str = creds.get(name, "x_credentials_expiration")

        profiles.append(
            {
                "name": name,
                "tenant": p_tenant,
                "account_id": p.get("account_id", ""),
                "role_name": p.get("role_name", ""),
                "enabled": enabled,
                "credentials_expiration": exp_str,
            }
        )

    result = {
        "sso": {
            "start_url": primary["start_url"],
            "region": primary["region"],
            "valid": primary["valid"],
            "expires_at": primary["expires_at"],
            "session_name": primary["session_name"],
            "refreshable": primary["refreshable"],
        },
        "tenants": tenant_statuses,
        "global_ca_bundle": config.ca_bundle,
        "default_profile": config.default_profile,
        "profiles": profiles,
    }

    if json_output:
        print(json.dumps(result, indent=2))
    else:
        for ts in tenant_statuses:
            prefix = f"[{ts['name']}] " if len(tenant_statuses) > 1 else ""
            log.info(
                "%sSSO Valid: %s (Expires: %s, silent refresh %s)",
                prefix,
                ts["valid"],
                ts["expires_at"],
                "available" if ts["refreshable"] else "unavailable",
            )
        for p in profiles:
            status_str = "Enabled" if p["enabled"] else "Disabled"
            t_tag = f" ({p['tenant']})" if len(tenant_statuses) > 1 else ""
            log.info(
                "Profile: %s%s [%s] - Expires: %s",
                p["name"],
                t_tag,
                status_str,
                p["credentials_expiration"],
            )
