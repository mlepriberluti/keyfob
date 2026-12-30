import os
import re
from dataclasses import dataclass
from pathlib import Path

from ruamel.yaml import YAML
from ruamel.yaml.scalarstring import DoubleQuotedScalarString

from .errors import ExitCode, KeyfobError
from .logger import log

#: Default name of the ``[sso-session]`` block in ``~/.aws/config``.
DEFAULT_SSO_SESSION_NAME = "keyfob"

#: Default logical tenant name for legacy single-tenant ``accounts.yaml`` files.
DEFAULT_TENANT_NAME = "default"

_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
_SESSION_RE = re.compile(r"^[A-Za-z0-9_.-]{1,64}$")


@dataclass(frozen=True)
class TenantConfig:
    """Resolved settings for one AWS IAM Identity Center (SSO) tenant.

    ``ca_bundle_mode`` is one of:
    - ``"inherit"``: use the global ``ca_bundle`` (or env / standard roots).
    - ``"custom"``: use ``ca_bundle`` (a PEM path specific to this tenant).
    - ``"none"``: explicitly use standard public roots, ignoring any global ``ca_bundle``.
    """

    name: str
    sso_start_url: str
    sso_region: str
    sso_session_name: str
    ca_bundle: str | None = None
    ca_bundle_mode: str = "inherit"


def default_session_name_for_tenant(tenant_name: str, is_single_legacy: bool = False) -> str:
    """Compute a clean, unique ``[sso-session <name>]`` identifier for a tenant."""
    if is_single_legacy or tenant_name == DEFAULT_TENANT_NAME:
        return DEFAULT_SSO_SESSION_NAME
    slug = re.sub(r"[^A-Za-z0-9_.-]+", "-", tenant_name).strip("-") or "tenant"
    return f"keyfob-{slug}"[:64]


def expand_yaml_env(val):
    if isinstance(val, str):
        return os.path.expandvars(val)
    if isinstance(val, dict):
        return {k: expand_yaml_env(v) for k, v in val.items()}
    if isinstance(val, list):
        return [expand_yaml_env(v) for v in val]
    return val


def _parse_ca_bundle_setting(raw_value) -> tuple[str, str | None, str | None]:
    """Return ``(mode, path, error_message)`` for a tenant's optional ``ca_bundle`` key."""
    if raw_value is None:
        return "inherit", None, None
    if raw_value is False:
        return "none", None, None
    if raw_value is True:
        return "inherit", None, "'ca_bundle' must be a path string or false (not true)"
    if isinstance(raw_value, str):
        cleaned = raw_value.strip()
        if cleaned == "" or cleaned.lower() == "none":
            return "none", None, None
        return "custom", cleaned, None
    return (
        "inherit",
        None,
        f"'ca_bundle' must be a string path or false, found {type(raw_value).__name__}",
    )


def validate_config_dict(raw_data, path_label: str = "accounts.yaml") -> None:
    """Validate an ``accounts.yaml`` mapping (single-tenant or multi-tenant)."""
    problems: list[str] = []

    if raw_data is None:
        raise KeyfobError(f"{path_label} is empty.", ExitCode.USAGE_ERROR)
    if not isinstance(raw_data, dict):
        raise KeyfobError(
            f"{path_label} must contain a mapping at the top level, "
            f"found {type(raw_data).__name__}.",
            ExitCode.USAGE_ERROR,
        )

    global_ca = raw_data.get("ca_bundle")
    if global_ca is not None and not isinstance(global_ca, str):
        problems.append(f"'ca_bundle' must be a string path, found {type(global_ca).__name__}")

    default_profile = raw_data.get("default_profile")
    if default_profile is not None and not isinstance(default_profile, str):
        problems.append(
            f"'default_profile' must be a string, found {type(default_profile).__name__}"
        )

    raw_tenants = raw_data.get("tenants")
    tenant_names: set[str] = set()
    used_sessions: set[str] = set()

    if raw_tenants is not None:
        if not isinstance(raw_tenants, dict) or not raw_tenants:
            problems.append("'tenants' must be a non-empty mapping of tenant name -> settings")
        else:
            for t_name, t_cfg in raw_tenants.items():
                if not isinstance(t_name, str) or not _NAME_RE.fullmatch(t_name):
                    problems.append(
                        f"tenant {t_name!r}: name must be 1-64 characters of A-Z a-z 0-9 . _ -"
                    )
                    continue
                tenant_names.add(t_name)
                if not isinstance(t_cfg, dict):
                    problems.append(f"tenant '{t_name}': must be a mapping")
                    continue

                for key in ("sso_start_url", "sso_region"):
                    val = t_cfg.get(key)
                    if not val or not isinstance(val, str):
                        problems.append(
                            f"tenant '{t_name}': '{key}' is required and must be a non-empty string"
                        )

                sess = t_cfg.get("sso_session_name")
                if sess is not None and (
                    not isinstance(sess, str) or not _SESSION_RE.fullmatch(sess)
                ):
                    problems.append(
                        f"tenant '{t_name}': 'sso_session_name' must be 1-64 characters of "
                        f"A-Z a-z 0-9 . _ -, found {sess!r}"
                    )
                else:
                    resolved_sess = sess or default_session_name_for_tenant(t_name)
                    if resolved_sess in used_sessions:
                        problems.append(
                            f"tenant '{t_name}': duplicate sso_session_name '{resolved_sess}'"
                        )
                    used_sessions.add(resolved_sess)

                _, _, ca_err = _parse_ca_bundle_setting(t_cfg.get("ca_bundle"))
                if ca_err:
                    problems.append(f"tenant '{t_name}': {ca_err}")
    else:
        for key in ("sso_start_url", "sso_region"):
            value = raw_data.get(key)
            if not value or not isinstance(value, str):
                problems.append(f"'{key}' is required and must be a non-empty string")

        session_name = raw_data.get("sso_session_name")
        if session_name is not None and (
            not isinstance(session_name, str) or not _SESSION_RE.fullmatch(session_name)
        ):
            problems.append(
                "'sso_session_name' must be 1-64 characters of A-Z a-z 0-9 . _ -, "
                f"found {session_name!r}"
            )
        tenant_names.add(DEFAULT_TENANT_NAME)

    multi_tenant = len(tenant_names) > 1

    profiles = raw_data.get("profiles")
    if profiles is None:
        problems.append("'profiles' is required")
    elif not isinstance(profiles, list):
        problems.append(f"'profiles' must be a list, found {type(profiles).__name__}")
    else:
        seen: set[str] = set()
        for index, profile in enumerate(profiles):
            where = f"profiles[{index}]"
            if not isinstance(profile, dict):
                problems.append(f"{where} must be a mapping")
                continue

            name = profile.get("profile")
            if not name or not isinstance(name, str):
                problems.append(f"{where}: 'profile' is required and must be a string")
            else:
                where = f"profile '{name}'"
                if name in seen:
                    problems.append(f"{where}: duplicate profile name")
                seen.add(name)

            account_id = profile.get("account_id")
            if account_id is None:
                problems.append(f"{where}: 'account_id' is required")
            elif not re.fullmatch(r"\d{12}", str(account_id)):
                problems.append(
                    f"{where}: 'account_id' must be 12 digits, found {account_id!r}"
                )
            elif not isinstance(account_id, str):
                problems.append(
                    f"{where}: quote 'account_id' in YAML so it stays a string "
                    f'(account_id: "{account_id}")'
                )

            role = profile.get("role_name")
            if not role or not isinstance(role, str):
                problems.append(f"{where}: 'role_name' is required and must be a string")

            prof_tenant = profile.get("tenant")
            if prof_tenant is not None:
                if not isinstance(prof_tenant, str) or prof_tenant not in tenant_names:
                    problems.append(
                        f"{where}: 'tenant' references unknown tenant {prof_tenant!r}"
                    )
            elif multi_tenant:
                problems.append(
                    f"{where}: 'tenant' is required when multiple tenants are configured"
                )

        if (
            isinstance(default_profile, str)
            and default_profile.strip()
            and default_profile.strip() not in seen
        ):
            problems.append(
                f"'default_profile' references unknown profile {default_profile!r}"
            )

    if problems:
        raise KeyfobError(
            f"{path_label} is invalid:\n  - " + "\n  - ".join(problems),
            ExitCode.USAGE_ERROR,
        )


def write_new_config(
    path: Path,
    sso_start_url: str = "",
    sso_region: str = "",
    profiles: list[dict] | None = None,
    session_name: str | None = None,
    ca_bundle: str | None = None,
    default_profile: str | None = None,
    tenants: dict[str, dict] | None = None,
) -> None:
    """Validate and atomically write a fresh ``accounts.yaml`` (single or multi-tenant)."""
    data: dict = {}
    if tenants:
        if ca_bundle and ca_bundle.strip():
            data["ca_bundle"] = ca_bundle.strip()
        formatted_tenants: dict = {}
        for t_name, t_cfg in tenants.items():
            entry: dict = {
                "sso_start_url": str(t_cfg.get("sso_start_url", "")).strip(),
                "sso_region": str(t_cfg.get("sso_region", "")).strip(),
            }
            if t_cfg.get("sso_session_name"):
                entry["sso_session_name"] = str(t_cfg["sso_session_name"]).strip()
            if "ca_bundle" in t_cfg and t_cfg["ca_bundle"] is not None:
                entry["ca_bundle"] = t_cfg["ca_bundle"]
            formatted_tenants[t_name] = entry
        data["tenants"] = formatted_tenants
    else:
        data["sso_start_url"] = sso_start_url.strip()
        data["sso_region"] = sso_region.strip()
        if session_name and session_name.strip():
            data["sso_session_name"] = session_name.strip()
        if ca_bundle and ca_bundle.strip():
            data["ca_bundle"] = ca_bundle.strip()

    if default_profile and default_profile.strip():
        data["default_profile"] = default_profile.strip()

    formatted_profiles: list[dict] = []
    for p in profiles or []:
        prof_entry: dict = {
            "profile": str(p.get("profile", "")).strip(),
            "account_id": DoubleQuotedScalarString(str(p.get("account_id", "")).strip()),
            "role_name": str(p.get("role_name", "")).strip(),
            "enabled": bool(p.get("enabled", True)),
        }
        if p.get("tenant"):
            prof_entry["tenant"] = str(p["tenant"]).strip()
        formatted_profiles.append(prof_entry)
    data["profiles"] = formatted_profiles

    validate_config_dict(data, str(path))

    yaml_rt = YAML(typ="rt")
    yaml_rt.preserve_quotes = True
    yaml_rt.indent(mapping=2, sequence=4, offset=2)

    from .awsfiles import atomic_write

    mode = path.stat().st_mode & 0o777 if path.exists() else 0o600
    atomic_write(path, lambda f: yaml_rt.dump(data, f), mode, secure_dir=False)
    log.info("Wrote configuration to %s (%d profile(s)).", path, len(formatted_profiles))


class AccountsConfig:
    def __init__(self, path: Path):
        self.path = path
        self.raw_data: dict = {}
        self.expanded_data: dict = {}
        self.load()

    def load(self):
        if not self.path.exists():
            raise KeyfobError(
                f"{self.path} not found. Run `keyfob init` or `keyfob discover` to create it.",
                ExitCode.FILESYSTEM_ERROR,
            )

        yaml_rt = YAML(typ="rt")
        yaml_rt.preserve_quotes = True
        try:
            with open(self.path) as f:
                self.raw_data = yaml_rt.load(f)
        except Exception as e:
            raise KeyfobError(f"{self.path} is not valid YAML: {e}", ExitCode.USAGE_ERROR) from e

        self.validate()
        self.expanded_data = expand_yaml_env(self.raw_data)

    def validate(self):
        validate_config_dict(self.raw_data, str(self.path))

    def save(self):
        self.validate()
        self.expanded_data = expand_yaml_env(self.raw_data)

        yaml_rt = YAML(typ="rt")
        yaml_rt.preserve_quotes = True
        yaml_rt.indent(mapping=2, sequence=4, offset=2)

        from .awsfiles import atomic_write

        mode = self.path.stat().st_mode & 0o777 if self.path.exists() else 0o600
        atomic_write(self.path, lambda f: yaml_rt.dump(self.raw_data, f), mode, secure_dir=False)
        log.info("Successfully saved %s", self.path)

    @property
    def tenants(self) -> list[TenantConfig]:
        raw_tenants = self.expanded_data.get("tenants")
        if isinstance(raw_tenants, dict) and raw_tenants:
            resolved: list[TenantConfig] = []
            for t_name, t_cfg in raw_tenants.items():
                mode, ca_path, _ = _parse_ca_bundle_setting(t_cfg.get("ca_bundle"))
                sess = t_cfg.get("sso_session_name") or default_session_name_for_tenant(t_name)
                resolved.append(
                    TenantConfig(
                        name=t_name,
                        sso_start_url=t_cfg.get("sso_start_url", ""),
                        sso_region=t_cfg.get("sso_region", ""),
                        sso_session_name=sess,
                        ca_bundle=ca_path,
                        ca_bundle_mode=mode,
                    )
                )
            return resolved

        return [
            TenantConfig(
                name=DEFAULT_TENANT_NAME,
                sso_start_url=self.expanded_data.get("sso_start_url", ""),
                sso_region=self.expanded_data.get("sso_region", ""),
                sso_session_name=(
                    self.expanded_data.get("sso_session_name") or DEFAULT_SSO_SESSION_NAME
                ),
                ca_bundle=None,
                ca_bundle_mode="inherit",
            )
        ]

    @property
    def is_multi_tenant(self) -> bool:
        return len(self.tenants) > 1

    @property
    def default_tenant_name(self) -> str:
        return self.tenants[0].name

    def get_tenant(self, name: str | None = None) -> TenantConfig:
        all_tenants = self.tenants
        if not name:
            return all_tenants[0]
        for t in all_tenants:
            if t.name == name:
                return t
        available = ", ".join(t.name for t in all_tenants)
        raise KeyfobError(
            f"Unknown tenant '{name}'. Configured tenant(s): {available}",
            ExitCode.USAGE_ERROR,
        )

    def tenant_for_profile(self, profile: dict) -> TenantConfig:
        return self.get_tenant(profile.get("tenant"))

    def ensure_multi_tenant_layout(self, primary_name: str = DEFAULT_TENANT_NAME) -> str:
        """Promote a legacy top-level config into ``tenants:`` in-place while preserving profiles."""
        if isinstance(self.raw_data.get("tenants"), dict):
            return next(iter(self.raw_data["tenants"].keys()))

        start_url = self.raw_data.pop("sso_start_url")
        region = self.raw_data.pop("sso_region")
        sess = self.raw_data.pop("sso_session_name", None)

        primary_entry: dict = {
            "sso_start_url": start_url,
            "sso_region": region,
        }
        if sess:
            primary_entry["sso_session_name"] = sess
        else:
            primary_entry["sso_session_name"] = DEFAULT_SSO_SESSION_NAME

        self.raw_data["tenants"] = {primary_name: primary_entry}
        for p in self.raw_data.get("profiles", []):
            if isinstance(p, dict) and not p.get("tenant"):
                p["tenant"] = primary_name
        return primary_name

    @property
    def sso_start_url(self) -> str:
        return self.tenants[0].sso_start_url

    @property
    def sso_region(self) -> str:
        return self.tenants[0].sso_region

    @property
    def sso_session_name(self) -> str:
        return self.tenants[0].sso_session_name

    @property
    def ca_bundle(self) -> str | None:
        return self.expanded_data.get("ca_bundle")

    @property
    def default_profile(self) -> str | None:
        value = self.expanded_data.get("default_profile")
        if isinstance(value, str) and value.strip():
            return value.strip()
        return None

    def get_profiles(self, only_enabled: bool = False, tenant: str | None = None):
        profiles = self.expanded_data.get("profiles", [])
        if tenant is not None:
            # Validate requested tenant exists.
            self.get_tenant(tenant)
            default_t = self.default_tenant_name
            profiles = [p for p in profiles if (p.get("tenant") or default_t) == tenant]
        if only_enabled:
            return [p for p in profiles if p.get("enabled", True)]
        return profiles
