"""Filesystem roots for everything keyfob reads or writes.

Every path is resolved through environment-variable overrides so tests stay
hermetic and never read or overwrite a user's real ``~/.aws`` or config files.
"""

import os
from pathlib import Path


def _env_path(name: str) -> Path | None:
    """Return ``$name`` as an expanded Path, or None if unset/empty."""
    value = os.environ.get(name)
    return Path(value).expanduser() if value else None


def config_dir() -> Path:
    """Configuration directory. Honours ``XDG_CONFIG_HOME`` when set."""
    xdg = _env_path("XDG_CONFIG_HOME")
    if xdg is not None:
        return xdg / "keyfob"
    return Path.home() / ".config" / "keyfob"


def default_config_file() -> Path:
    """Default ``accounts.yaml`` path. ``KEYFOB_CONFIG`` overrides it."""
    return _env_path("KEYFOB_CONFIG") or config_dir() / "accounts.yaml"


def aws_dir() -> Path:
    """The AWS configuration root. ``KEYFOB_AWS_DIR`` overrides ``~/.aws``."""
    return _env_path("KEYFOB_AWS_DIR") or Path.home() / ".aws"


def aws_config_file() -> Path:
    """``~/.aws/config``, or ``AWS_CONFIG_FILE`` if redirected."""
    return _env_path("AWS_CONFIG_FILE") or aws_dir() / "config"


def aws_credentials_file() -> Path:
    """``~/.aws/credentials``, or ``AWS_SHARED_CREDENTIALS_FILE`` if redirected."""
    return _env_path("AWS_SHARED_CREDENTIALS_FILE") or aws_dir() / "credentials"


def sso_cache_dir() -> Path:
    """Where botocore / AWS CLI caches SSO tokens."""
    return aws_dir() / "sso" / "cache"


def cli_cache_dir() -> Path:
    """Where the AWS CLI caches assumed-role credentials."""
    return aws_dir() / "cli" / "cache"


def state_dir() -> Path:
    """Keyfob's own runtime state root. ``KEYFOB_HOME`` overrides ``~/.keyfob``."""
    return _env_path("KEYFOB_HOME") or Path.home() / ".keyfob"


def log_dir() -> Path:
    """Log destination. ``KEYFOB_LOG_DIR`` overrides ``<state_dir>/logs``."""
    return _env_path("KEYFOB_LOG_DIR") or state_dir() / "logs"


def backup_dir() -> Path:
    """Where credential backups are kept, away from ``~/.aws`` itself."""
    return state_dir() / "backups"


def discovery_cache_file() -> Path:
    """Cached SSO account/role discovery response (``~/.keyfob/discovery_cache.json``)."""
    return state_dir() / "discovery_cache.json"
