import argparse
import json
import os
import re
import shutil
import sys
from collections.abc import Callable
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path

from botocore.exceptions import BotoCoreError, ClientError

from . import __version__, paths
from .awsfiles import AWSFilesManager, file_lock
from .cabundle import configure_ca_bundle
from .config import DEFAULT_SSO_SESSION_NAME, AccountsConfig, write_new_config
from .credentials import CredentialsManager
from .discover import (
    DEFAULT_DISCOVERY_CACHE_TTL_SECONDS,
    discover_accounts_cached,
    emit_discovery_result,
)
from .errors import ExitCode, KeyfobError
from .logger import log, setup_logging
from .sso import SSOSession
from .status import check_status
from .tls import fail_closed_on_unverified_requests


class _Parser(argparse.ArgumentParser):
    """ArgumentParser that reports usage errors as ExitCode.USAGE_ERROR (1)."""

    def error(self, message: str):
        self.print_usage(sys.stderr)
        self.exit(ExitCode.USAGE_ERROR, f"{self.prog}: error: {message}\n")


@dataclass
class Context:
    """Everything a subcommand handler needs, built once in main()."""

    args: argparse.Namespace
    config: AccountsConfig
    sso: SSOSession
    aws_mgr: AWSFilesManager
    cred_mgr: CredentialsManager


def _add_tls_args(p: argparse.ArgumentParser, is_subparser: bool = False) -> None:
    suppress_or_none = argparse.SUPPRESS if is_subparser else None
    suppress_or_false = argparse.SUPPRESS if is_subparser else False

    p.add_argument(
        "--ca-bundle",
        metavar="PATH",
        default=suppress_or_none,
        help="Path to a custom/corporate CA bundle PEM file",
    )
    p.add_argument(
        "--no-ca-bundle",
        action="store_true",
        default=suppress_or_false,
        help="Disable explicit CA bundle and use the system/default trust store",
    )


def build_parser() -> argparse.ArgumentParser:
    """Construct the CLI parser. Separate from main() so tests can introspect it."""
    parser = _Parser(
        prog="keyfob",
        description="Keyfob: AWS IAM Identity Center (SSO) credential helper",
    )
    parser.add_argument("--verbose", action="store_true", help="Enable debug logging")
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")

    parser.add_argument(
        "--config",
        default=str(paths.default_config_file()),
        help="Path to accounts.yaml (default: ~/.config/keyfob/accounts.yaml or $KEYFOB_CONFIG)",
    )
    parser.add_argument(
        "--non-interactive",
        action="store_true",
        help="Never prompt and never open a browser; exit 4 if login is required",
    )
    _add_tls_args(parser, is_subparser=False)

    subparsers = parser.add_subparsers(dest="command", required=True)

    status_p = subparsers.add_parser("status", help="Show SSO session and profile expiration status")
    status_p.add_argument("--json", action="store_true", help="Output as JSON for machine parsing")
    _add_tls_args(status_p, is_subparser=True)

    renew_p = subparsers.add_parser("renew", help="Renew credentials for enabled profiles")
    renew_p.add_argument("--profile", nargs="+", help="Specific profile(s) to renew")
    renew_p.add_argument("--dry-run", action="store_true", help="Show what would be renewed without writing")
    _add_tls_args(renew_p, is_subparser=True)

    login_p = subparsers.add_parser("login", help="Force an interactive SSO browser login")
    _add_tls_args(login_p, is_subparser=True)

    reset_p = subparsers.add_parser("reset", help="Clear local AWS credentials and caches")
    reset_p.add_argument("-y", "--yes", action="store_true", help="Skip confirmation prompt")
    _add_tls_args(reset_p, is_subparser=True)

    doctor_p = subparsers.add_parser("doctor", help="Diagnose the environment and configuration")
    doctor_p.add_argument("--json", action="store_true", help="Output diagnostics as JSON")
    _add_tls_args(doctor_p, is_subparser=True)

    discover_p = subparsers.add_parser(
        "discover", help="Sign in and list accessible AWS SSO accounts and roles"
    )
    discover_p.add_argument("--start-url", help="IAM Identity Center start URL")
    discover_p.add_argument("--region", help="IAM Identity Center AWS region")
    discover_p.add_argument(
        "--session-name",
        help=f"SSO session name (default: from config or '{DEFAULT_SSO_SESSION_NAME}')",
    )
    discover_p.add_argument("--json", action="store_true", help="Output discovered accounts as JSON")
    discover_p.add_argument(
        "--refresh",
        action="store_true",
        help="Bypass the local discovery cache and query AWS IAM Identity Center live",
    )
    discover_p.add_argument(
        "--cache-ttl",
        type=int,
        default=DEFAULT_DISCOVERY_CACHE_TTL_SECONDS,
        help="Discovery cache lifetime in seconds (default: 86400 = 24h; 0 disables cache)",
    )
    _add_tls_args(discover_p, is_subparser=True)

    init_p = subparsers.add_parser("init", help="Create or overwrite accounts.yaml")
    init_p.add_argument("--start-url", required=True, help="IAM Identity Center start URL")
    init_p.add_argument("--region", required=True, help="IAM Identity Center AWS region")
    init_p.add_argument(
        "--session-name",
        default=DEFAULT_SSO_SESSION_NAME,
        help=f"SSO session name (default: '{DEFAULT_SSO_SESSION_NAME}')",
    )
    init_p.add_argument("--ca-bundle-config", help="Optional ca_bundle path to record in accounts.yaml")
    init_p.add_argument(
        "--profiles-json",
        help="Path to a JSON file containing profile objects to write into accounts.yaml",
    )
    init_p.add_argument(
        "--force", action="store_true", help="Overwrite an existing accounts.yaml file"
    )
    _add_tls_args(init_p, is_subparser=True)

    enable_p = subparsers.add_parser("enable", help="Enable one or more profiles")
    enable_p.add_argument("profile", nargs="+", help="Profile(s) to enable")
    _add_tls_args(enable_p, is_subparser=True)

    disable_p = subparsers.add_parser("disable", help="Disable one or more profiles")
    disable_p.add_argument("profile", nargs="+", help="Profile(s) to disable")
    _add_tls_args(disable_p, is_subparser=True)

    add_profile_p = subparsers.add_parser("add-profile", help="Add one or more new profiles")
    add_profile_p.add_argument("--name", help="Profile name")
    add_profile_p.add_argument("--account-id", help="12-digit AWS Account ID")
    add_profile_p.add_argument("--role", help="SSO Role Name")
    add_profile_p.add_argument(
        "--profiles-json",
        help="Path to a JSON file containing profile objects to append atomically",
    )
    _add_tls_args(add_profile_p, is_subparser=True)

    remove_profile_p = subparsers.add_parser("remove-profile", help="Remove a profile from accounts.yaml")
    remove_profile_p.add_argument("profile", nargs="+", help="Profile(s) to remove")
    _add_tls_args(remove_profile_p, is_subparser=True)

    set_default_p = subparsers.add_parser(
        "set-default",
        help="Set (or clear) the profile copied into AWS [default] credentials",
    )
    set_default_p.add_argument("profile", nargs="?", help="Profile name to use as AWS [default]")
    set_default_p.add_argument(
        "--clear",
        action="store_true",
        help="Clear the default profile selection and remove keyfob-managed [default] credentials",
    )
    _add_tls_args(set_default_p, is_subparser=True)

    get_creds_p = subparsers.add_parser(
        "get-credentials", help="Emit JSON for AWS credential_process"
    )
    get_creds_p.add_argument("--profile", required=True, help="Profile to fetch credentials for")
    _add_tls_args(get_creds_p, is_subparser=True)

    cleanup_p = subparsers.add_parser(
        "cleanup",
        help="Inspect and remove unmanaged, duplicate, or stale profiles across ~/.aws/config and ~/.aws/credentials",
    )
    cleanup_p.add_argument(
        "--list",
        action="store_true",
        help="List all profiles across ~/.aws/config and ~/.aws/credentials with managed/duplicate status",
    )
    cleanup_p.add_argument(
        "--remove",
        nargs="+",
        help="Specific profile name(s) to remove from ~/.aws/config, ~/.aws/credentials, and accounts.yaml if present",
    )
    cleanup_p.add_argument(
        "--duplicates",
        action="store_true",
        help="Remove unmanaged profiles duplicating an account+role and deduplicate repeated INI sections",
    )
    cleanup_p.add_argument(
        "--unmanaged",
        action="store_true",
        help="Remove all unmanaged profiles not in accounts.yaml (preserves [default] unless explicitly named)",
    )
    cleanup_p.add_argument(
        "--prune-sso-sessions",
        action="store_true",
        help="Remove unreferenced [sso-session] sections from ~/.aws/config",
    )
    cleanup_p.add_argument(
        "--no-prune-sso-sessions",
        action="store_true",
        help="Keep unreferenced [sso-session] sections during cleanup",
    )
    cleanup_p.add_argument(
        "--no-deduplicate",
        action="store_true",
        help="Do not deduplicate repeated INI sections during cleanup",
    )
    cleanup_p.add_argument(
        "--dry-run",
        action="store_true",
        help="Preview what would be removed without modifying any files",
    )
    cleanup_p.add_argument(
        "-y", "--yes",
        action="store_true",
        help="Apply changes without interactive confirmation",
    )
    cleanup_p.add_argument(
        "--json",
        action="store_true",
        help="Output inspection or cleanup summary as JSON",
    )
    _add_tls_args(cleanup_p, is_subparser=True)

    return parser


# --------------------------------------------------------------------------
# Pre-config commands (run without requiring an existing accounts.yaml)
# --------------------------------------------------------------------------

def _run_discover_preconfig(args: argparse.Namespace, config_path: Path) -> ExitCode:
    start_url = getattr(args, "start_url", None)
    region = getattr(args, "region", None)
    session_name = getattr(args, "session_name", None)

    if (not start_url or not region) and config_path.exists():
        cfg = AccountsConfig(config_path)
        start_url = start_url or cfg.sso_start_url
        region = region or cfg.sso_region
        session_name = session_name or cfg.sso_session_name

    if not start_url or not region:
        raise KeyfobError(
            "Provide --start-url and --region (or configure accounts.yaml first).",
            ExitCode.USAGE_ERROR,
        )

    sso = SSOSession(start_url.strip(), region.strip(), session_name or DEFAULT_SSO_SESSION_NAME)
    accounts, from_cache, cached_at = discover_accounts_cached(
        sso,
        non_interactive=getattr(args, "non_interactive", False),
        refresh=getattr(args, "refresh", False),
        cache_ttl_seconds=getattr(args, "cache_ttl", DEFAULT_DISCOVERY_CACHE_TTL_SECONDS),
    )
    emit_discovery_result(
        sso,
        accounts,
        as_json=getattr(args, "json", False),
        cached=from_cache,
        cached_at=cached_at,
    )
    return ExitCode.SUCCESS


def _run_init_preconfig(args: argparse.Namespace, config_path: Path) -> ExitCode:
    if config_path.exists() and not getattr(args, "force", False):
        raise KeyfobError(
            f"{config_path} already exists. Re-run with --force to overwrite it.",
            ExitCode.USAGE_ERROR,
        )

    profiles: list[dict] = []
    profiles_json = getattr(args, "profiles_json", None)
    if profiles_json:
        try:
            raw = Path(profiles_json).read_text(encoding="utf-8")
            parsed = json.loads(raw)
        except (OSError, json.JSONDecodeError) as e:
            raise KeyfobError(f"Could not read --profiles-json: {e}", ExitCode.USAGE_ERROR) from e
        if not isinstance(parsed, list):
            raise KeyfobError("--profiles-json must contain a JSON array.", ExitCode.USAGE_ERROR)
        profiles = parsed

    existing_default: str | None = None
    if config_path.exists():
        try:
            existing_cfg = AccountsConfig(config_path)
            if existing_cfg.default_profile and any(
                str(p.get("profile", "")).strip() == existing_cfg.default_profile for p in profiles
            ):
                existing_default = existing_cfg.default_profile
        except KeyfobError:
            pass

    write_new_config(
        path=config_path,
        sso_start_url=args.start_url,
        sso_region=args.region,
        profiles=profiles,
        session_name=args.session_name,
        ca_bundle=getattr(args, "ca_bundle_config", None),
        default_profile=existing_default,
    )
    return ExitCode.SUCCESS


# --------------------------------------------------------------------------
# Handlers. Each returns an ExitCode; none call sys.exit directly.
# --------------------------------------------------------------------------

def _cmd_status(ctx: Context) -> ExitCode:
    check_status(ctx.config, ctx.sso, ctx.aws_mgr, ctx.args.json)
    return ExitCode.SUCCESS


def _cmd_login(ctx: Context) -> ExitCode:
    profiles = ctx.config.get_profiles(only_enabled=True)
    if not profiles:
        raise KeyfobError("No enabled profiles to login with.", ExitCode.USAGE_ERROR)

    if getattr(ctx.args, "non_interactive", False):
        raise KeyfobError(
            "login needs a browser; re-run without --non-interactive.",
            ExitCode.SSO_LOGIN_REQUIRED,
        )

    ctx.aws_mgr.update_config(
        ctx.config.sso_start_url,
        ctx.config.sso_region,
        profiles,
        ctx.config.sso_session_name,
    )

    if not ctx.sso.sso_login(profiles[0].get("profile")):
        return ExitCode.FAILURE

    if not ctx.sso.can_refresh():
        log.warning(
            "Signed in, but the cached token carries no refresh token: unattended "
            "renewal is unavailable. Check your IAM Identity Center session policy."
        )
    return ExitCode.SUCCESS


def _cmd_reset(ctx: Context) -> ExitCode:
    if not ctx.args.yes:
        if getattr(ctx.args, "non_interactive", False) or not sys.stdin.isatty():
            raise KeyfobError(
                "reset is destructive; re-run with --yes to confirm.", ExitCode.USAGE_ERROR
            )
        log.warning("This clears all local AWS credentials and cached SSO tokens.")
        if input("Type RESET to confirm: ").strip() != "RESET":
            log.info("Aborted; nothing was changed.")
            return ExitCode.SUCCESS

    failures = []

    log.info("Clearing local credentials...")
    if ctx.aws_mgr.credentials_path.exists():
        try:
            ctx.aws_mgr.clear_credentials()
            log.info("Cleared %s", ctx.aws_mgr.credentials_path)
        except OSError as e:
            failures.append(f"clear credentials: {e}")
            log.error("Failed to clear credentials: %s", e)

    log.info("Logging out of AWS SSO...")
    try:
        ctx.sso.logout()
    except (ClientError, BotoCoreError) as e:
        failures.append(f"SSO logout: {e}")
        log.warning("Server-side SSO logout failed: %s", e)

    log.info("Clearing AWS cache directories...")
    for cache_dir in (paths.sso_cache_dir(), paths.cli_cache_dir()):
        if cache_dir.exists():
            shutil.rmtree(cache_dir, ignore_errors=True)

    removed = ctx.aws_mgr.purge_backups()
    if removed:
        log.info("Removed %d credential backup(s).", removed)

    cache_file = paths.discovery_cache_file()
    if cache_file.exists():
        cache_file.unlink(missing_ok=True)

    if failures:
        log.error("Reset completed with problems: %s", "; ".join(failures))
        return ExitCode.PARTIAL_SUCCESS

    log.info(
        "Local credentials and cached SSO tokens cleared. Note: this clears LOCAL state "
        "only — the IAM Identity Center session stays valid until it expires or is revoked."
    )
    return ExitCode.SUCCESS


def _cmd_enable_disable(ctx: Context) -> ExitCode:
    wanted = {
        name.strip()
        for value in ctx.args.profile
        for name in value.split(",")
        if name.strip()
    }
    target = ctx.args.command == "enable"

    known = {p.get("profile") for p in ctx.config.raw_data.get("profiles", [])}
    unknown = wanted - known
    if unknown:
        log.warning("Unknown profile(s) ignored: %s", ", ".join(sorted(unknown)))

    modified = False
    for p in ctx.config.raw_data.get("profiles", []):
        if p.get("profile") in wanted:
            if p.get("enabled", True) != target:
                p["enabled"] = target
                modified = True
                log.info("Profile %s %s.", p.get("profile"), "enabled" if target else "disabled")

    if modified:
        ctx.config.save()
    else:
        log.info("No changes made.")

    if unknown and not modified:
        return ExitCode.USAGE_ERROR
    return ExitCode.SUCCESS


def _cmd_doctor(ctx: Context) -> ExitCode:
    from .doctor import run_doctor

    return run_doctor(
        Path(ctx.args.config).resolve(),
        bundle_override=getattr(ctx.args, "ca_bundle", None),
        no_bundle=getattr(ctx.args, "no_ca_bundle", False),
        as_json=getattr(ctx.args, "json", False),
    )


def _cmd_discover(ctx: Context) -> ExitCode:
    return _run_discover_preconfig(ctx.args, Path(ctx.args.config).resolve())


def _cmd_init(ctx: Context) -> ExitCode:
    return _run_init_preconfig(ctx.args, Path(ctx.args.config).resolve())


def _cmd_add_profile(ctx: Context) -> ExitCode:
    from ruamel.yaml.scalarstring import DoubleQuotedScalarString

    batch_path = getattr(ctx.args, "profiles_json", None)
    entries: list[dict] = []

    if batch_path:
        try:
            raw = json.loads(Path(batch_path).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as e:
            raise KeyfobError(f"Could not read --profiles-json: {e}", ExitCode.USAGE_ERROR) from e
        if not isinstance(raw, list) or not raw:
            raise KeyfobError(
                "--profiles-json must contain a non-empty JSON list of profiles.",
                ExitCode.USAGE_ERROR,
            )
        for idx, item in enumerate(raw):
            if not isinstance(item, dict):
                raise KeyfobError(
                    f"--profiles-json[{idx}] must be an object.", ExitCode.USAGE_ERROR
                )
            entries.append(
                {
                    "name": str(item.get("profile") or item.get("name") or "").strip(),
                    "account_id": str(item.get("account_id") or "").strip(),
                    "role": str(item.get("role_name") or item.get("role") or "").strip(),
                    "enabled": bool(item.get("enabled", True)),
                }
            )
    else:
        name = (ctx.args.name or "").strip()
        account_id = (ctx.args.account_id or "").strip()
        role = (ctx.args.role or "").strip()
        if not (name and account_id and role):
            raise KeyfobError(
                "Specify --name, --account-id, and --role (or pass --profiles-json).",
                ExitCode.USAGE_ERROR,
            )
        entries.append({"name": name, "account_id": account_id, "role": role, "enabled": True})

    profiles = ctx.config.raw_data.setdefault("profiles", [])
    existing_names = {p.get("profile") for p in profiles}
    batch_names: set[str] = set()

    for entry in entries:
        name = entry["name"]
        account_id = entry["account_id"]
        role = entry["role"]
        if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$", name):
            raise KeyfobError(f"Invalid profile name: {name!r}.", ExitCode.USAGE_ERROR)
        if not re.match(r"^[0-9]{12}$", account_id):
            raise KeyfobError(
                f"Invalid account ID for '{name}': must be exactly 12 digits.",
                ExitCode.USAGE_ERROR,
            )
        if not re.match(r"^[A-Za-z0-9+=,.@_-]{1,64}$", role):
            raise KeyfobError(f"Invalid role name for '{name}'.", ExitCode.USAGE_ERROR)
        if name in existing_names or name in batch_names:
            raise KeyfobError(f"Profile {name} already exists.", ExitCode.USAGE_ERROR)
        batch_names.add(name)

    for entry in entries:
        profiles.append(
            {
                "profile": entry["name"],
                "account_id": DoubleQuotedScalarString(entry["account_id"]),
                "role_name": entry["role"],
                "enabled": entry["enabled"],
            }
        )

    ctx.config.save()
    if len(entries) == 1:
        log.info("Added profile %s.", entries[0]["name"])
    else:
        log.info("Added %d profiles.", len(entries))
    return ExitCode.SUCCESS


def _cmd_remove_profile(ctx: Context) -> ExitCode:
    wanted = {
        name.strip()
        for value in ctx.args.profile
        for name in value.split(",")
        if name.strip()
    }
    profiles = ctx.config.raw_data.get("profiles", [])
    before = len(profiles)
    remaining = [p for p in profiles if p.get("profile") not in wanted]

    if len(remaining) == before:
        raise KeyfobError(
            f"Profile(s) not found: {', '.join(sorted(wanted))}", ExitCode.USAGE_ERROR
        )

    ctx.config.raw_data["profiles"] = remaining
    if ctx.config.default_profile in wanted:
        ctx.config.raw_data.pop("default_profile", None)
        creds = ctx.aws_mgr.read_credentials()
        if ctx.aws_mgr.sync_default_credentials(creds, None):
            ctx.aws_mgr.write_credentials(creds)
    ctx.config.save()
    ctx.aws_mgr.cleanup_aws_files(
        remove_profiles=wanted,
        deduplicate=False,
        prune_orphaned_sso_sessions=False,
        managed_session_name=ctx.config.sso_session_name,
    )
    log.info("Removed %d profile(s).", before - len(remaining))
    return ExitCode.SUCCESS


def _cmd_set_default(ctx: Context) -> ExitCode:
    if getattr(ctx.args, "clear", False):
        ctx.config.raw_data.pop("default_profile", None)
        ctx.config.save()
        creds = ctx.aws_mgr.read_credentials()
        if ctx.aws_mgr.sync_default_credentials(creds, None):
            ctx.aws_mgr.write_credentials(creds)
        log.info("Cleared AWS [default] profile selection.")
        return ExitCode.SUCCESS

    target = (ctx.args.profile or "").strip()
    if not target:
        raise KeyfobError(
            "Specify a profile name or pass --clear to unset [default].",
            ExitCode.USAGE_ERROR,
        )

    known = {p.get("profile") for p in ctx.config.get_profiles(only_enabled=False)}
    if target not in known:
        raise KeyfobError(f"Profile '{target}' not found in accounts.yaml.", ExitCode.USAGE_ERROR)

    ctx.config.raw_data["default_profile"] = target
    ctx.config.save()

    creds = ctx.aws_mgr.read_credentials()
    if ctx.aws_mgr.sync_default_credentials(creds, target):
        ctx.aws_mgr.write_credentials(creds)
        log.info("Set AWS [default] credentials to profile '%s'.", target)
    else:
        log.info(
            "Saved default_profile '%s' (no active credentials yet — run `keyfob renew`).",
            target,
        )
    return ExitCode.SUCCESS


def _cmd_get_credentials(ctx: Context) -> ExitCode:
    profiles = ctx.config.get_profiles(only_enabled=False)
    target = next((p for p in profiles if p.get("profile") == ctx.args.profile), None)
    if not target:
        raise KeyfobError(f"Profile {ctx.args.profile} not found", ExitCode.USAGE_ERROR)
    ctx.cred_mgr.print_credential_process(str(target["account_id"]), target["role_name"])
    return ExitCode.SUCCESS


def _expiry_iso(expiration_ms: int) -> str:
    dt = datetime.fromtimestamp(expiration_ms / 1000, tz=timezone.utc).replace(microsecond=0)
    return dt.isoformat().replace("+00:00", "Z")


def _select_profiles(ctx: Context) -> list:
    requested = getattr(ctx.args, "profile", None)
    if not requested:
        return ctx.config.get_profiles(only_enabled=True)

    all_profiles = ctx.config.get_profiles(only_enabled=False)
    known = {p.get("profile") for p in all_profiles}
    unknown = set(requested) - known
    if unknown:
        raise KeyfobError(
            f"Unknown profile(s): {', '.join(sorted(unknown))}", ExitCode.USAGE_ERROR
        )
    return [p for p in all_profiles if p.get("profile") in set(requested)]


def _cmd_renew(ctx: Context) -> ExitCode:
    profiles = _select_profiles(ctx)

    if ctx.args.dry_run:
        if not profiles:
            log.info("[dry-run] no enabled profiles; nothing would be renewed.")
        else:
            for p in profiles:
                log.info(
                    "[dry-run] would renew %s (%s/%s)",
                    p.get("profile"),
                    p.get("account_id"),
                    p.get("role_name"),
                )
        log.info(
            "[dry-run] would write %s and %s",
            ctx.aws_mgr.config_path,
            ctx.aws_mgr.credentials_path,
        )
        return ExitCode.SUCCESS

    ctx.aws_mgr.update_config(
        ctx.config.sso_start_url,
        ctx.config.sso_region,
        profiles,
        ctx.config.sso_session_name,
    )

    if not profiles:
        log.info("No enabled profiles.")
        return ExitCode.SUCCESS

    ctx.sso.ensure_fresh()

    if not ctx.sso.is_token_valid():
        if getattr(ctx.args, "non_interactive", False):
            raise KeyfobError(
                "SSO session expired and cannot be refreshed silently; sign in again.",
                ExitCode.SSO_LOGIN_REQUIRED,
            )
        log.info("SSO token invalid, initiating login...")
        if not ctx.sso.sso_login(profiles[0].get("profile")):
            raise KeyfobError("Login failed", ExitCode.SSO_LOGIN_REQUIRED)

    log.info("Fetching STS credentials...")
    results, errors = ctx.cred_mgr.fetch_all(profiles)

    creds = ctx.aws_mgr.read_credentials()
    for profile_name, cred in results.items():
        if not creds.has_section(profile_name):
            creds.add_section(profile_name)
        creds.set(profile_name, "aws_access_key_id", cred["accessKeyId"])
        creds.set(profile_name, "aws_secret_access_key", cred["secretAccessKey"])
        creds.set(profile_name, "aws_session_token", cred["sessionToken"])
        creds.set(profile_name, "x_credentials_expiration", _expiry_iso(cred["expiration"]))

    for profile_name in errors:
        if creds.has_section(profile_name):
            creds.remove_option(profile_name, "x_credentials_expiration")

    default_synced = False
    default_profile = getattr(ctx.config, "default_profile", None)
    if default_profile:
        default_synced = ctx.aws_mgr.sync_default_credentials(creds, default_profile)
        if default_synced:
            log.info("Synced AWS [default] credentials from '%s'.", default_profile)

    if results or default_synced:
        ctx.aws_mgr.write_credentials(creds)

    log.info("Renewed %d/%d profiles.", len(results), len(profiles))
    if errors:
        for name, message in sorted(errors.items()):
            log.error("  %s: %s", name, message)
        return ExitCode.PARTIAL_SUCCESS if results else ExitCode.FAILURE
    return ExitCode.SUCCESS


def _run_cleanup(args, config_path: Path) -> ExitCode:
    """Inspect or clean up unmanaged/duplicate profiles across AWS CLI files."""
    aws_mgr = AWSFilesManager()
    config: AccountsConfig | None = None
    managed_profiles: list[dict] = []
    session_name = DEFAULT_SSO_SESSION_NAME

    if config_path.exists():
        try:
            config = AccountsConfig(config_path)
            managed_profiles = config.get_profiles(only_enabled=False)
            session_name = config.sso_session_name
        except KeyfobError:
            config = None

    has_action = bool(
        getattr(args, "remove", None)
        or getattr(args, "duplicates", False)
        or getattr(args, "unmanaged", False)
        or getattr(args, "prune_sso_sessions", False)
    )
    if getattr(args, "list", False) or not has_action:
        report = aws_mgr.inspect_aws_profiles(
            managed_profiles=managed_profiles,
            managed_session_name=session_name,
        )
        if getattr(args, "json", False):
            print(json.dumps(report, indent=2))
            return ExitCode.SUCCESS

        profs = report["profiles"]
        if not profs and not report["orphaned_sso_sessions"]:
            log.info("No profiles found in %s or %s.", report["config_path"], report["credentials_path"])
            return ExitCode.SUCCESS

        log.info("AWS CLI profiles (%d total):", len(profs))
        for p in profs:
            tags: list[str] = ["managed" if p["managed"] else "unmanaged"]
            if p["duplicate_of"]:
                tags.append(f"duplicate of {p['duplicate_of']}")
            if p["duplicate_section"]:
                tags.append("duplicate section")
            where = "+".join(
                part
                for part, flag in (("config", p["in_config"]), ("credentials", p["in_credentials"]))
                if flag
            )
            detail = (
                f"{p['account_id']}/{p['role_name']}"
                if p.get("account_id") and p.get("role_name")
                else ("static keys" if p["has_static_keys"] else "config only")
            )
            log.info("  %-36s [%s] (%s; %s)", p["name"], ", ".join(tags), where, detail)

        if report["orphaned_sso_sessions"]:
            log.info(
                "Orphaned [sso-session] block(s): %s",
                ", ".join(report["orphaned_sso_sessions"]),
            )
        return ExitCode.SUCCESS

    report = aws_mgr.inspect_aws_profiles(
        managed_profiles=managed_profiles,
        managed_session_name=session_name,
    )

    targets: set[str] = set()
    if getattr(args, "remove", None):
        for val in args.remove:
            for item in val.split(","):
                cleaned = item.strip()
                if cleaned:
                    targets.add(cleaned)

    if getattr(args, "duplicates", False):
        for p in report["profiles"]:
            if not p["managed"] and not p["is_default"] and p["duplicate_of"]:
                targets.add(p["name"])

    if getattr(args, "unmanaged", False):
        for p in report["profiles"]:
            if not p["managed"] and not p["is_default"]:
                targets.add(p["name"])

    deduplicate = not getattr(args, "no_deduplicate", False)
    prune_sessions = (
        not getattr(args, "no_prune_sso_sessions", False)
        and (bool(targets) or getattr(args, "prune_sso_sessions", False) or getattr(args, "duplicates", False))
    )
    dry_run = getattr(args, "dry_run", False)

    if not dry_run and not getattr(args, "yes", False):
        if getattr(args, "non_interactive", False):
            raise KeyfobError(
                "Pass --yes with --non-interactive (or --dry-run to preview).",
                ExitCode.USAGE_ERROR,
            )
        preview = aws_mgr.cleanup_aws_files(
            remove_profiles=targets,
            deduplicate=deduplicate,
            prune_orphaned_sso_sessions=prune_sessions,
            managed_session_name=session_name,
            dry_run=True,
        )
        if not preview["changed"]:
            log.info("Nothing to clean up.")
            return ExitCode.SUCCESS
        log.warning(
            "This will modify %s / %s (backups will be saved to %s).",
            aws_mgr.config_path,
            aws_mgr.credentials_path,
            paths.backup_dir(),
        )
        if preview["removed_from_config"]:
            log.warning("  Remove from config: %s", ", ".join(preview["removed_from_config"]))
        if preview["removed_from_credentials"]:
            log.warning(
                "  Remove from credentials: %s", ", ".join(preview["removed_from_credentials"])
            )
        if preview["pruned_sso_sessions"]:
            log.warning("  Prune sso-sessions: %s", ", ".join(preview["pruned_sso_sessions"]))
        try:
            answer = input("Proceed? [y/N] ").strip().lower()
        except EOFError:
            answer = ""
        if answer not in ("y", "yes"):
            log.info("Cleanup cancelled.")
            return ExitCode.INTERRUPTED

    def _apply() -> dict:
        summary = aws_mgr.cleanup_aws_files(
            remove_profiles=targets,
            deduplicate=deduplicate,
            prune_orphaned_sso_sessions=prune_sessions,
            managed_session_name=session_name,
            dry_run=dry_run,
        )
        # Keep accounts.yaml in sync if the user explicitly removed a managed profile.
        removed_from_accounts: list[str] = []
        if not dry_run and config is not None and targets:
            existing = config.raw_data.get("profiles", [])
            kept = [p for p in existing if p.get("profile") not in targets]
            removed_from_accounts = [
                p.get("profile") for p in existing if p.get("profile") in targets
            ]
            if removed_from_accounts:
                config.raw_data["profiles"] = kept
                if config.default_profile in targets:
                    config.raw_data.pop("default_profile", None)
                config.save()
                summary["changed"] = True
        summary["removed_from_accounts"] = sorted(removed_from_accounts)
        return summary

    if dry_run:
        summary = _apply()
    else:
        with file_lock(aws_mgr.lock_path):
            summary = _apply()

    if getattr(args, "json", False):
        print(json.dumps(summary, indent=2))
        return ExitCode.SUCCESS

    prefix = "[dry-run] " if dry_run else ""
    if not summary["changed"]:
        log.info("%sNothing to clean up.", prefix)
        return ExitCode.SUCCESS

    if summary["removed_from_config"]:
        log.info(
            "%sRemoved %d profile(s) from config: %s",
            prefix,
            len(summary["removed_from_config"]),
            ", ".join(summary["removed_from_config"]),
        )
    if summary["removed_from_credentials"]:
        log.info(
            "%sRemoved %d profile(s) from credentials: %s",
            prefix,
            len(summary["removed_from_credentials"]),
            ", ".join(summary["removed_from_credentials"]),
        )
    if summary["deduplicated_config"] or summary["deduplicated_credentials"]:
        log.info(
            "%sDeduplicated repeated section(s): config=%s credentials=%s",
            prefix,
            ", ".join(summary["deduplicated_config"]) or "none",
            ", ".join(summary["deduplicated_credentials"]) or "none",
        )
    if summary["pruned_sso_sessions"]:
        log.info(
            "%sPruned orphaned [sso-session] block(s): %s",
            prefix,
            ", ".join(summary["pruned_sso_sessions"]),
        )
    if summary["removed_from_accounts"]:
        log.info(
            "%sRemoved from accounts.yaml: %s",
            prefix,
            ", ".join(summary["removed_from_accounts"]),
        )
    if not dry_run and (summary["config_backup"] or summary["credentials_backup"]):
        log.info("Backups saved in %s.", paths.backup_dir())
    return ExitCode.SUCCESS


def _cmd_cleanup(ctx: Context) -> ExitCode:
    return _run_cleanup(ctx.args, Path(ctx.args.config).expanduser().resolve())


HANDLERS: dict[str, Callable[[Context], ExitCode]] = {
    "status": _cmd_status,
    "renew": _cmd_renew,
    "login": _cmd_login,
    "reset": _cmd_reset,
    "enable": _cmd_enable_disable,
    "disable": _cmd_enable_disable,
    "add-profile": _cmd_add_profile,
    "remove-profile": _cmd_remove_profile,
    "set-default": _cmd_set_default,
    "get-credentials": _cmd_get_credentials,
    "doctor": _cmd_doctor,
    "discover": _cmd_discover,
    "init": _cmd_init,
    "cleanup": _cmd_cleanup,
}

_MUTATING_COMMANDS = frozenset(
    {
        "renew",
        "reset",
        "enable",
        "disable",
        "add-profile",
        "remove-profile",
        "set-default",
        "login",
        "init",
    }
)


def main():
    args = build_parser().parse_args()
    setup_logging(args.verbose)

    try:
        if hasattr(os, "geteuid") and os.geteuid() == 0:
            raise KeyfobError(
                "Do not run keyfob as root — it creates root-owned files in ~/.aws.",
                ExitCode.USAGE_ERROR,
            )

        handler = HANDLERS.get(args.command)
        if handler is None:
            raise KeyfobError(f"Unhandled command: {args.command}", ExitCode.USAGE_ERROR)

        config_path = Path(args.config).expanduser().resolve()

        fail_closed_on_unverified_requests()
        ca_bundle_arg = getattr(args, "ca_bundle", None)
        no_ca_bundle_arg = getattr(args, "no_ca_bundle", False)

        trust = configure_ca_bundle(
            config_path=config_path,
            bundle_override=ca_bundle_arg,
            no_bundle=no_ca_bundle_arg,
        )
        log.debug("TLS trust source: %s", trust.describe())

        if args.command == "doctor":
            from .doctor import run_doctor

            sys.exit(
                run_doctor(
                    config_path,
                    bundle_override=ca_bundle_arg,
                    no_bundle=no_ca_bundle_arg,
                    as_json=args.json,
                )
            )

        if args.command == "discover":
            sys.exit(_run_discover_preconfig(args, config_path))

        if args.command == "init":
            aws_mgr = AWSFilesManager()
            with file_lock(aws_mgr.lock_path):
                sys.exit(_run_init_preconfig(args, config_path))

        if args.command == "cleanup":
            sys.exit(_run_cleanup(args, config_path))

        config = AccountsConfig(config_path)
        sso = SSOSession(
            config.sso_start_url, config.sso_region, config.sso_session_name
        )
        aws_mgr = AWSFilesManager()
        ctx = Context(
            args=args,
            config=config,
            sso=sso,
            aws_mgr=aws_mgr,
            cred_mgr=CredentialsManager(sso),
        )

        if args.command in _MUTATING_COMMANDS:
            with file_lock(aws_mgr.lock_path):
                sys.exit(handler(ctx))
        sys.exit(handler(ctx))

    except KeyfobError as e:
        log.error(str(e))
        sys.exit(e.code)
    except KeyboardInterrupt:
        log.warning("Interrupted.")
        sys.exit(ExitCode.INTERRUPTED)
    except Exception:
        log.exception("Unexpected error")
        sys.exit(ExitCode.FAILURE)
