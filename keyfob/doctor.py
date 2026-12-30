"""Environment diagnostics for keyfob."""

import json
import os
import platform
import sys
import warnings
from datetime import datetime, timezone
from pathlib import Path

from . import paths
from .errors import ExitCode
from .logger import log, redact


class Check:
    def __init__(self, name: str, ok: bool, detail: str, fatal: bool = True):
        self.name = name
        self.ok = ok
        self.detail = detail
        self.fatal = fatal


def _check_python() -> Check:
    version = platform.python_version()
    ok = sys.version_info >= (3, 10)
    return Check("Python", ok, f"{version} ({sys.executable})")


def _check_dependencies() -> list[Check]:
    checks = []
    for module in ("boto3", "botocore", "ruamel.yaml"):
        try:
            __import__(module)
            checks.append(Check(module, True, "importable"))
        except ImportError as e:
            checks.append(Check(module, False, f"not importable: {e}"))
    return checks


def _check_aws_cli() -> Check:
    """Advisory only — keyfob talks to AWS OIDC/SSO directly via boto3."""
    from .sso import aws_cli_banner, find_aws_cli_v2, find_shadowing_cli

    v2 = find_aws_cli_v2()
    shadow = find_shadowing_cli()

    if v2 and not shadow:
        return Check("AWS CLI", True, f"{aws_cli_banner(v2)} at {v2}", fatal=False)
    if v2:
        return Check(
            "AWS CLI",
            False,
            f"{aws_cli_banner(shadow)} at {shadow} shadows v2 at {v2} — "
            "remove it with `pip uninstall awscli`",
            fatal=False,
        )
    if shadow:
        return Check(
            "AWS CLI",
            False,
            f"{aws_cli_banner(shadow)} at {shadow} and no v2 found (keyfob works without it)",
            fatal=False,
        )
    return Check("AWS CLI", True, "not installed (optional — keyfob does not need it)", fatal=False)


def _check_permissions() -> list[Check]:
    checks = []
    for label, path, want_mode in (
        ("~/.aws", paths.aws_dir(), 0o700),
        ("credentials", paths.aws_credentials_file(), 0o600),
        ("~/.keyfob", paths.state_dir(), 0o700),
    ):
        if not path.exists():
            checks.append(Check(label, True, "not present yet", fatal=False))
            continue
        if os.name == "nt":
            checks.append(Check(label, True, f"present at {path}", fatal=False))
            continue
        mode = path.stat().st_mode & 0o777
        ok = (mode & 0o077) == 0
        checks.append(
            Check(label, ok, f"{oct(mode)} (want {oct(want_mode)}) at {path}", fatal=not ok)
        )
    return checks


def _check_config(config_path: Path) -> Check:
    if not config_path.exists():
        return Check(
            "accounts.yaml",
            False,
            f"not found at {config_path} — run `keyfob init` or Setup Wizard",
        )
    try:
        from .config import AccountsConfig

        config = AccountsConfig(config_path)
        count = len(config.get_profiles())
        enabled = len(config.get_profiles(only_enabled=True))
        t_count = len(config.tenants)
        tenant_note = f", {t_count} tenants" if t_count > 1 else ""
        return Check(
            "accounts.yaml",
            True,
            f"{count} profiles ({enabled} enabled{tenant_note}) at {config_path}",
        )
    except Exception as e:
        return Check("accounts.yaml", False, str(e).replace("\n", " "))


def _check_sso_cache() -> list[Check]:
    checks = []
    cache_dir = paths.sso_cache_dir()
    if not cache_dir.exists():
        return [Check("SSO cache", True, "no cached session yet (login required)", fatal=False)]

    corrupt = []
    tokens = 0
    for entry in sorted(cache_dir.glob("*.json")):
        try:
            with open(entry) as f:
                data = json.load(f)
        except (OSError, json.JSONDecodeError) as e:
            corrupt.append(f"{entry.name}: {e}")
            continue
        if isinstance(data, dict) and "accessToken" in data:
            tokens += 1

    if corrupt:
        checks.append(Check("SSO cache", False, "corrupt file(s): " + "; ".join(corrupt)))
    else:
        checks.append(Check("SSO cache", True, f"{tokens} token file(s), all parseable"))
    return checks


def _check_unattended_renewal(config_path: Path) -> list[Check]:
    checks: list[Check] = []
    try:
        from .config import AccountsConfig
        from .sso import SSOSession

        config = AccountsConfig(config_path)
    except Exception as e:
        return [Check("SSO session", False, f"cannot read config: {e}", fatal=False)]

    aws_config = paths.aws_config_file()
    config_text = aws_config.read_text() if aws_config.exists() else ""
    multi = config.is_multi_tenant

    for tenant in config.tenants:
        label_suffix = f" ({tenant.name})" if multi else ""
        session_name = tenant.sso_session_name

        if f"[sso-session {session_name}]" in config_text:
            checks.append(
                Check(
                    f"SSO session{label_suffix}",
                    True,
                    f"[sso-session {session_name}] present in {aws_config}",
                )
            )
        else:
            checks.append(
                Check(
                    f"SSO session{label_suffix}",
                    False,
                    f"no [sso-session {session_name}] in {aws_config} — run `keyfob renew` to write it",
                    fatal=False,
                )
            )

        sso = SSOSession(tenant.sso_start_url, tenant.sso_region, session_name)
        if not sso.get_token_path().exists():
            checks.append(
                Check(
                    f"Unattended renewal{label_suffix}",
                    False,
                    "no cached token — sign in once",
                    fatal=False,
                )
            )
        elif sso.can_refresh():
            checks.append(
                Check(
                    f"Unattended renewal{label_suffix}",
                    True,
                    "cached token carries a usable refresh token",
                )
            )
        else:
            checks.append(
                Check(
                    f"Unattended renewal{label_suffix}",
                    False,
                    "cached token has no refresh token — run `keyfob reset --yes && keyfob login`",
                    fatal=False,
                )
            )
    return checks


def _check_clock() -> Check:
    now = datetime.now(timezone.utc)
    return Check("Clock", True, f"{now.isoformat(timespec='seconds')} (UTC)", fatal=False)


def _check_tls(
    config_path: Path | None = None,
    bundle_override: str | None = None,
    no_bundle: bool = False,
) -> list[Check]:
    from .cabundle import configure_ca_bundle
    from .tls import truststore_is_injected

    checks = []
    trust = configure_ca_bundle(
        config_path=config_path,
        bundle_override=bundle_override,
        no_bundle=no_bundle,
    )

    if trust.kind in ("explicit-bundle", "combined-bundle"):
        exists = trust.bundle is not None and os.path.exists(trust.bundle)
        checks.append(Check("TLS trust", exists, trust.describe() + ("" if exists else " (MISSING)")))
    else:
        checks.append(Check("TLS trust", True, trust.describe()))

    if config_path and config_path.exists():
        try:
            from .cabundle import resolve_trust_for_tenant
            from .config import AccountsConfig

            cfg = AccountsConfig(config_path)
            if cfg.is_multi_tenant:
                for tenant in cfg.tenants:
                    t_trust = resolve_trust_for_tenant(
                        tenant_ca_bundle=tenant.ca_bundle,
                        tenant_ca_bundle_mode=tenant.ca_bundle_mode,
                        global_ca_bundle=cfg.ca_bundle,
                        bundle_override=bundle_override,
                        no_bundle=no_bundle,
                    )
                    t_ok = True
                    if tenant.ca_bundle_mode == "custom" and tenant.ca_bundle:
                        t_ok = os.path.exists(
                            os.path.expandvars(os.path.expanduser(tenant.ca_bundle))
                        )
                    checks.append(
                        Check(
                            f"TLS trust ({tenant.name})",
                            t_ok,
                            t_trust.describe() + ("" if t_ok else f" ({tenant.ca_bundle} MISSING)"),
                        )
                    )
        except Exception:
            pass

    if truststore_is_injected():
        checks.append(
            Check(
                "TLS threading",
                True,
                "truststore active — credential fetches use one client per thread",
                fatal=False,
            )
        )

    from urllib3.exceptions import InsecureRequestWarning

    armed = any(
        f[0] == "error" and f[2] is InsecureRequestWarning for f in warnings.filters
    )
    checks.append(
        Check("TLS fail-closed", armed, "unverified requests raise instead of warning")
    )
    return checks


def run_doctor(
    config_path: Path,
    bundle_override: str | None = None,
    no_bundle: bool = False,
    as_json: bool = False,
) -> ExitCode:
    checks: list[Check] = [_check_python()]
    checks += _check_dependencies()
    checks.append(_check_aws_cli())
    checks.append(_check_config(config_path))
    checks += _check_permissions()
    checks += _check_sso_cache()
    checks += _check_unattended_renewal(config_path)
    checks += _check_tls(
        config_path=config_path,
        bundle_override=bundle_override,
        no_bundle=no_bundle,
    )
    checks.append(_check_clock())

    failures = sum(1 for c in checks if not c.ok and c.fatal)

    if as_json:
        payload = {
            "ok": failures == 0,
            "checks": [
                {
                    "name": c.name,
                    "ok": c.ok,
                    "fatal": c.fatal,
                    "detail": redact(c.detail),
                }
                for c in checks
            ],
        }
        print(json.dumps(payload, indent=2))
        return ExitCode.FAILURE if failures else ExitCode.SUCCESS

    width = max(len(c.name) for c in checks)
    for check in checks:
        mark = "ok  " if check.ok else ("FAIL" if check.fatal else "warn")
        log.info("[%s] %-*s  %s", mark, width, check.name, check.detail)

    if failures:
        log.error("%d check(s) failed.", failures)
        return ExitCode.FAILURE
    log.info("All checks passed.")
    return ExitCode.SUCCESS
