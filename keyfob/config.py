import os
import re
from pathlib import Path

from ruamel.yaml import YAML
from ruamel.yaml.scalarstring import DoubleQuotedScalarString

from .errors import ExitCode, KeyfobError
from .logger import log

#: Default name of the ``[sso-session]`` block in ``~/.aws/config``.
DEFAULT_SSO_SESSION_NAME = "keyfob"


def expand_yaml_env(val):
    if isinstance(val, str):
        return os.path.expandvars(val)
    if isinstance(val, dict):
        return {k: expand_yaml_env(v) for k, v in val.items()}
    if isinstance(val, list):
        return [expand_yaml_env(v) for v in val]
    return val


def validate_config_dict(raw_data, path_label: str = "accounts.yaml") -> None:
    """Validate an ``accounts.yaml`` mapping, reporting all problems at once."""
    problems: list[str] = []

    if raw_data is None:
        raise KeyfobError(f"{path_label} is empty.", ExitCode.USAGE_ERROR)
    if not isinstance(raw_data, dict):
        raise KeyfobError(
            f"{path_label} must contain a mapping at the top level, "
            f"found {type(raw_data).__name__}.",
            ExitCode.USAGE_ERROR,
        )

    for key in ("sso_start_url", "sso_region"):
        value = raw_data.get(key)
        if not value or not isinstance(value, str):
            problems.append(f"'{key}' is required and must be a non-empty string")

    session_name = raw_data.get("sso_session_name")
    if session_name is not None and (
        not isinstance(session_name, str)
        or not re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", session_name)
    ):
        problems.append(
            "'sso_session_name' must be 1-64 characters of A-Z a-z 0-9 . _ -, "
            f"found {session_name!r}"
        )

    ca_bundle = raw_data.get("ca_bundle")
    if ca_bundle is not None and not isinstance(ca_bundle, str):
        problems.append(f"'ca_bundle' must be a string path, found {type(ca_bundle).__name__}")

    default_profile = raw_data.get("default_profile")
    if default_profile is not None and not isinstance(default_profile, str):
        problems.append(
            f"'default_profile' must be a string, found {type(default_profile).__name__}"
        )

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
    sso_start_url: str,
    sso_region: str,
    profiles: list[dict],
    session_name: str | None = None,
    ca_bundle: str | None = None,
    default_profile: str | None = None,
) -> None:
    """Validate and atomically write a fresh ``accounts.yaml``."""
    data: dict = {
        "sso_start_url": sso_start_url.strip(),
        "sso_region": sso_region.strip(),
    }
    if session_name and session_name.strip():
        data["sso_session_name"] = session_name.strip()
    if ca_bundle and ca_bundle.strip():
        data["ca_bundle"] = ca_bundle.strip()
    if default_profile and default_profile.strip():
        data["default_profile"] = default_profile.strip()

    formatted_profiles: list[dict] = []
    for p in profiles:
        formatted_profiles.append(
            {
                "profile": str(p.get("profile", "")).strip(),
                "account_id": DoubleQuotedScalarString(str(p.get("account_id", "")).strip()),
                "role_name": str(p.get("role_name", "")).strip(),
                "enabled": bool(p.get("enabled", True)),
            }
        )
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
        yaml_rt = YAML(typ="rt")
        yaml_rt.preserve_quotes = True
        yaml_rt.indent(mapping=2, sequence=4, offset=2)

        from .awsfiles import atomic_write

        mode = self.path.stat().st_mode & 0o777 if self.path.exists() else 0o600
        atomic_write(self.path, lambda f: yaml_rt.dump(self.raw_data, f), mode, secure_dir=False)
        log.info("Successfully saved %s", self.path)

    @property
    def sso_start_url(self) -> str:
        return self.expanded_data.get("sso_start_url", "")

    @property
    def sso_region(self) -> str:
        return self.expanded_data.get("sso_region", "")

    @property
    def sso_session_name(self) -> str:
        return self.expanded_data.get("sso_session_name") or DEFAULT_SSO_SESSION_NAME

    @property
    def ca_bundle(self) -> str | None:
        return self.expanded_data.get("ca_bundle")

    @property
    def default_profile(self) -> str | None:
        value = self.expanded_data.get("default_profile")
        if isinstance(value, str) and value.strip():
            return value.strip()
        return None

    def get_profiles(self, only_enabled: bool = False):
        profiles = self.expanded_data.get("profiles", [])
        if only_enabled:
            return [p for p in profiles if p.get("enabled", True)]
        return profiles
