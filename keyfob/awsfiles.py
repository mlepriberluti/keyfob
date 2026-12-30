import configparser
import contextlib
import os
import re
import tempfile
from datetime import datetime, timezone
from pathlib import Path

from . import paths
from .errors import ExitCode, KeyfobError
from .logger import log

#: Keys update_config manages itself. Anything else found in an adopted section
#: (such as `output` or `cli_pager`) is carried across verbatim.
_MANAGED_KEYS = frozenset(
    {
        "sso_start_url",
        "sso_region",
        "sso_session",
        "sso_account_id",
        "sso_role_name",
        "region",
    }
)

#: Requesting this scope makes IAM Identity Center issue a refresh token
#: alongside the access token so sessions can renew unattended.
SSO_REGISTRATION_SCOPES = "sso:account:access"

_BLOCK_PLACEHOLDER = "\x00keyfob_managed_block\x00"

_SECTION_HEADER = re.compile(r"^\s*\[(?P<name>[^\]]+)\]\s*$")
_MANAGED_MARKER = re.compile(r"^\s*#\s*(?:>>>|<<<)\s+.+?\s+(?:>>>|<<<)\s*$")
_EMPTY_MANAGED_WRAPPER = re.compile(
    r"(?:^|\n)# >>> (?P<tag>[^\n]+?) managed >>>\n(?:[ \t]*(?:#[^\n]*)?\n)*?# <<< (?P=tag) managed <<<\n?"
)


def _split_ini_blocks(text: str, *, is_config: bool) -> list[dict]:
    """Parse an INI file into lossless ``raw`` and ``section`` blocks.

    Keeps comments, blank lines, and ``# >>> ... >>>`` / ``# <<< ... <<<``
    managed-block markers intact so targeted section removal never corrupts
    unrelated sections or comment blocks.
    """
    blocks: list[dict] = []
    current_raw: list[str] = []
    current_sec: dict | None = None

    def flush_raw():
        nonlocal current_raw
        if current_raw:
            blocks.append({"type": "raw", "lines": current_raw})
            current_raw = []

    def flush_sec():
        nonlocal current_sec
        if current_sec is not None:
            blocks.append(current_sec)
            current_sec = None

    for line in text.splitlines(keepends=True):
        header = _SECTION_HEADER.match(line)
        if header:
            flush_raw()
            flush_sec()
            raw_name = header.group("name").strip()
            if is_config:
                if raw_name == "default":
                    kind, target = "profile", "default"
                elif raw_name.startswith("profile "):
                    kind, target = "profile", raw_name[len("profile ") :].strip()
                elif raw_name.startswith("sso-session "):
                    kind, target = "sso-session", raw_name[len("sso-session ") :].strip()
                else:
                    kind, target = "other", raw_name
            else:
                kind, target = "profile", raw_name
            current_sec = {
                "type": "section",
                "raw_name": raw_name,
                "kind": kind,
                "name": target,
                "lines": [line],
                "kv": {},
            }
            continue

        if _MANAGED_MARKER.match(line):
            if current_sec is not None:
                # Detach trailing blank lines before a marker so removing the
                # preceding section never eats the marker's spacing.
                trailing_blanks: list[str] = []
                while len(current_sec["lines"]) > 1 and current_sec["lines"][-1].strip() == "":
                    trailing_blanks.insert(0, current_sec["lines"].pop())
                flush_sec()
                current_raw.extend(trailing_blanks)
            current_raw.append(line)
            continue

        if current_sec is not None:
            current_sec["lines"].append(line)
            stripped = line.strip()
            if stripped and not stripped.startswith(("#", ";")) and "=" in stripped:
                k, _, v = stripped.partition("=")
                current_sec["kv"][k.strip()] = v.strip()
        else:
            current_raw.append(line)

    flush_raw()
    flush_sec()
    return blocks


def _render_ini_blocks(blocks: list[dict], *, strip_empty_wrappers: bool = False) -> str:
    text = "".join("".join(b["lines"]) for b in blocks)
    if strip_empty_wrappers:
        text = _EMPTY_MANAGED_WRAPPER.sub("\n", text)
    text = re.sub(r"\n{3,}", "\n\n", text)
    text = text.lstrip("\n")
    if text and not text.endswith("\n"):
        text += "\n"
    return text


def _extract_profile_sections(
    text: str,
    profile_names: set,
    session_name: str | None = None,
    session_names: set[str] | None = None,
) -> tuple[str, dict]:
    """Remove ``[profile <name>]`` sections for ``profile_names`` from ``text``.

    Returns the remaining text and ``{profile_name: {key: value}}`` for each
    section removed so non-managed keys can be preserved. Also drops any stray
    ``[sso-session <name>]`` sections outside the managed block to avoid
    duplicate session definitions.
    """
    target_sessions: set[str] = set(session_names or set())
    if session_name:
        target_sessions.add(session_name)

    if not profile_names and not target_sessions:
        return text, {}

    session_headers = {f"sso-session {s}" for s in target_sessions}

    lines = text.splitlines(keepends=True)
    kept: list[str] = []
    extracted: dict[str, dict] = {}
    current: str | None = None
    dropping = False

    for line in lines:
        header = _SECTION_HEADER.match(line)
        if header:
            name = header.group("name").strip()
            target = name[len("profile "):].strip() if name.startswith("profile ") else None
            current = target if target in profile_names else None
            dropping = name in session_headers
            if current is not None:
                extracted.setdefault(current, {})
                continue
            if dropping:
                continue
        if current is not None:
            stripped = line.strip()
            if stripped and not stripped.startswith(("#", ";")) and "=" in stripped:
                key, _, value = stripped.partition("=")
                extracted[current][key.strip()] = value.strip()
            continue
        if dropping:
            continue
        kept.append(line)

    return "".join(kept), extracted


def atomic_write(path: Path, write_fn, mode: int = 0o600, secure_dir: bool = False):
    """Write ``path`` atomically at ``mode``, never leaving a partial file behind."""
    d = path.parent
    if secure_dir:
        d.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            os.chmod(d, 0o700)
        except OSError:
            pass
    else:
        d.mkdir(parents=True, exist_ok=True)

    fd, tmp = tempfile.mkstemp(dir=d, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w") as f:
            write_fn(f)
            f.flush()
            os.fsync(f.fileno())
        try:
            os.chmod(tmp, mode)
        except OSError:
            pass
        os.replace(tmp, path)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


@contextlib.contextmanager
def file_lock(lock_path: Path):
    """Hold an exclusive non-blocking lock for the duration of the block."""
    lock_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(lock_path, "w") as handle:
        if os.name == "nt":
            import msvcrt

            try:
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)  # type: ignore[attr-defined]
            except OSError as e:
                raise KeyfobError(
                    "Another keyfob run is in progress.", ExitCode.LOCK_HELD
                ) from e
        else:
            import fcntl

            try:
                fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError as e:
                raise KeyfobError(
                    "Another keyfob run is in progress.", ExitCode.LOCK_HELD
                ) from e
        try:
            yield handle
        finally:
            if os.name == "nt":
                import msvcrt

                try:
                    handle.seek(0)
                    msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)  # type: ignore[attr-defined]
                except OSError:
                    pass


class AWSFilesManager:
    def __init__(self, aws_dir: Path | None = None):
        self.aws_dir = Path(aws_dir) if aws_dir is not None else paths.aws_dir()
        if aws_dir is not None:
            self.config_path = self.aws_dir / "config"
            self.credentials_path = self.aws_dir / "credentials"
        else:
            self.config_path = paths.aws_config_file()
            self.credentials_path = paths.aws_credentials_file()
        self.lock_path = self.aws_dir / ".keyfob.lock"

    def update_config(
        self,
        sso_start_url: str,
        sso_region: str,
        profiles: list,
        session_name: str = "keyfob",
    ):
        from .config import DEFAULT_TENANT_NAME, TenantConfig

        tenant = TenantConfig(
            name=DEFAULT_TENANT_NAME,
            sso_start_url=sso_start_url,
            sso_region=sso_region,
            sso_session_name=session_name,
        )
        self.update_config_tenants([tenant], profiles)

    def update_config_tenants(self, tenants: list, profiles: list):
        """Write one ``# >>> keyfob managed >>>`` block supporting 1 or many SSO tenants."""
        if not tenants:
            return

        config_content = ""
        if self.config_path.exists():
            with open(self.config_path) as f:
                config_content = f.read()

        pattern = re.compile(
            r"# >>> keyfob managed >>>.*?# <<< keyfob managed <<<\n?", re.DOTALL
        )
        had_managed_block = bool(pattern.search(config_content))
        unmanaged_content = pattern.sub(_BLOCK_PLACEHOLDER, config_content, count=1)

        tenants_by_name = {t.name: t for t in tenants}
        default_tenant = tenants[0]
        session_names = {t.sso_session_name for t in tenants}

        wanted = {p.get("profile") for p in profiles if p.get("profile")}
        unmanaged_content, adopted = _extract_profile_sections(
            unmanaged_content, wanted, session_names=session_names
        )
        if adopted and not had_managed_block:
            log.info(
                "Adopting %d pre-existing profile section(s) into the managed block: %s",
                len(adopted),
                ", ".join(sorted(adopted)),
            )

        managed_config = [
            "# >>> keyfob managed >>>",
            "# This block is managed by keyfob. Manual edits inside it will be overwritten.",
            "",
        ]

        for tenant in tenants:
            managed_config.append(f"[sso-session {tenant.sso_session_name}]")
            managed_config.append(f"sso_start_url = {tenant.sso_start_url}")
            managed_config.append(f"sso_region = {tenant.sso_region}")
            managed_config.append(f"sso_registration_scopes = {SSO_REGISTRATION_SCOPES}")
            managed_config.append("")

        for p in profiles:
            profile_name = p.get("profile")
            account_id = p.get("account_id")
            role_name = p.get("role_name")

            if not all([profile_name, account_id, role_name]):
                log.warning("Skipping incomplete profile entry: %s", p)
                continue

            tenant = tenants_by_name.get(p.get("tenant") or default_tenant.name, default_tenant)
            managed_config.append(f"[profile {profile_name}]")
            managed_config.append(f"sso_session = {tenant.sso_session_name}")
            managed_config.append(f"sso_account_id = {account_id}")
            managed_config.append(f"sso_role_name = {role_name}")
            managed_config.append(f"region = {tenant.sso_region}")
            for key, value in sorted(adopted.get(profile_name, {}).items()):
                if key not in _MANAGED_KEYS:
                    managed_config.append(f"{key} = {value}")
            managed_config.append("")

        managed_config.append("# <<< keyfob managed <<<")
        managed_config_text = "\n".join(managed_config) + "\n"

        if had_managed_block:
            new_content = unmanaged_content.replace(_BLOCK_PLACEHOLDER, managed_config_text, 1)
        else:
            base = unmanaged_content.rstrip("\n")
            new_content = (base + "\n\n" if base else "") + managed_config_text

        atomic_write(self.config_path, lambda f: f.write(new_content), 0o600, secure_dir=True)
        log.info("AWS config file updated.")

    def read_credentials(self) -> configparser.RawConfigParser:
        creds = configparser.RawConfigParser(strict=False)
        if self.credentials_path.exists():
            creds.read(self.credentials_path)
        return creds

    def clear_credentials(self):
        """Truncate the credentials file atomically at 0600."""
        atomic_write(self.credentials_path, lambda f: f.write(""), 0o600, secure_dir=True)

    def backup_config(self, keep: int = 3):
        """Snapshot ~/.aws/config into ~/.keyfob/backups at 0700/0600."""
        if not self.config_path.exists():
            return None

        backup_dir = paths.backup_dir()
        backup_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            os.chmod(backup_dir, 0o700)
        except OSError:
            pass

        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        destination = backup_dir / f"config.{stamp}.bak"
        content = self.config_path.read_text(encoding="utf-8")
        atomic_write(destination, lambda f: f.write(content), 0o600)

        existing = sorted(backup_dir.glob("config.*.bak"), reverse=True)
        for stale in existing[keep:]:
            stale.unlink(missing_ok=True)
        return destination

    def backup_credentials(self, keep: int = 3):
        """Snapshot the credentials file into ~/.keyfob/backups at 0700/0600."""
        if not self.credentials_path.exists():
            return None

        backup_dir = paths.backup_dir()
        backup_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        try:
            os.chmod(backup_dir, 0o700)
        except OSError:
            pass

        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        destination = backup_dir / f"credentials.{stamp}.bak"
        content = self.credentials_path.read_text()
        atomic_write(destination, lambda f: f.write(content), 0o600)

        existing = sorted(backup_dir.glob("credentials.*.bak"), reverse=True)
        for stale in existing[keep:]:
            stale.unlink(missing_ok=True)
        return destination

    def purge_backups(self):
        """Remove every credential and config backup. Called by ``reset``."""
        backup_dir = paths.backup_dir()
        if not backup_dir.exists():
            return 0
        removed = 0
        for pattern in ("credentials.*.bak", "config.*.bak"):
            for stale in backup_dir.glob(pattern):
                stale.unlink(missing_ok=True)
                removed += 1
        return removed

    def inspect_aws_profiles(
        self,
        managed_profiles: list[dict] | None = None,
        managed_session_name: str = "keyfob",
        managed_session_names: set[str] | None = None,
    ) -> dict:
        """Inventory every profile across ~/.aws/config and ~/.aws/credentials.

        Flags unmanaged profiles, exact duplicate INI sections, logical
        duplicates (unmanaged profiles sharing the same SSO account_id +
        role_name as a managed profile or another profile), and orphaned
        ``[sso-session ...]`` blocks.
        """
        managed_by_name: dict[str, dict] = {}
        managed_by_target: dict[tuple[str, str], str] = {}
        for p in managed_profiles or []:
            pname = str(p.get("profile", "")).strip()
            if not pname:
                continue
            managed_by_name[pname] = p
            acct = str(p.get("account_id", "")).strip()
            role = str(p.get("role_name", "")).strip()
            if acct and role:
                managed_by_target.setdefault((acct, role), pname)

        config_text = (
            self.config_path.read_text(encoding="utf-8") if self.config_path.exists() else ""
        )
        creds_text = (
            self.credentials_path.read_text(encoding="utf-8")
            if self.credentials_path.exists()
            else ""
        )

        config_blocks = _split_ini_blocks(config_text, is_config=True)
        creds_blocks = _split_ini_blocks(creds_text, is_config=False)

        profiles: dict[str, dict] = {}
        defined_sessions: list[str] = []
        referenced_sessions: set[str] = set()

        def ensure_entry(name: str) -> dict:
            if name not in profiles:
                managed = name in managed_by_name
                mp = managed_by_name.get(name, {})
                profiles[name] = {
                    "name": name,
                    "managed": managed,
                    "in_config": False,
                    "in_credentials": False,
                    "config_occurrences": 0,
                    "credentials_occurrences": 0,
                    "account_id": str(mp["account_id"]) if mp.get("account_id") else None,
                    "role_name": str(mp["role_name"]) if mp.get("role_name") else None,
                    "sso_session": None,
                    "has_static_keys": False,
                    "duplicate_of": None,
                    "duplicate_section": False,
                    "is_default": name == "default",
                    "managed_default_source": None,
                }
            return profiles[name]

        for b in config_blocks:
            if b["type"] != "section":
                continue
            if b["kind"] == "sso-session":
                if b["name"] not in defined_sessions:
                    defined_sessions.append(b["name"])
                continue
            if b["kind"] != "profile":
                continue
            entry = ensure_entry(b["name"])
            entry["in_config"] = True
            entry["config_occurrences"] += 1
            kv = b["kv"]
            if kv.get("sso_account_id"):
                entry["account_id"] = kv["sso_account_id"]
            if kv.get("sso_role_name"):
                entry["role_name"] = kv["sso_role_name"]
            if kv.get("sso_session"):
                entry["sso_session"] = kv["sso_session"]
                referenced_sessions.add(kv["sso_session"])

        for b in creds_blocks:
            if b["type"] != "section" or b["kind"] != "profile":
                continue
            entry = ensure_entry(b["name"])
            entry["in_credentials"] = True
            entry["credentials_occurrences"] += 1
            kv = b["kv"]
            if kv.get("aws_access_key_id"):
                entry["has_static_keys"] = True
            if b["name"] == "default" and kv.get("x_keyfob_default_source"):
                entry["managed_default_source"] = kv["x_keyfob_default_source"]
                entry["managed"] = True

        # Detect exact duplicate INI sections and logical (account_id, role_name) duplicates.
        unmanaged_by_target: dict[tuple[str, str], str] = {}
        for name in sorted(profiles):
            entry = profiles[name]
            if entry["config_occurrences"] > 1 or entry["credentials_occurrences"] > 1:
                entry["duplicate_section"] = True
            if entry["managed"] or entry["is_default"]:
                continue
            entry_acct = entry.get("account_id")
            entry_role = entry.get("role_name")
            if isinstance(entry_acct, str) and isinstance(entry_role, str) and entry_acct and entry_role:
                target_key = (entry_acct, entry_role)
                if target_key in managed_by_target:
                    entry["duplicate_of"] = managed_by_target[target_key]
                elif target_key in unmanaged_by_target:
                    entry["duplicate_of"] = unmanaged_by_target[target_key]
                else:
                    unmanaged_by_target[target_key] = name

        protected_sessions = set(managed_session_names or {managed_session_name})
        orphaned_sessions = [
            s
            for s in defined_sessions
            if s not in protected_sessions and s not in referenced_sessions
        ]

        ordered = sorted(
            profiles.values(),
            key=lambda e: (e["managed"], e["is_default"], e["name"].lower()),
        )
        return {
            "config_path": str(self.config_path),
            "credentials_path": str(self.credentials_path),
            "profiles": ordered,
            "orphaned_sso_sessions": orphaned_sessions,
        }

    def cleanup_aws_files(
        self,
        remove_profiles: set[str] | None = None,
        *,
        deduplicate: bool = True,
        prune_orphaned_sso_sessions: bool = True,
        managed_session_name: str = "keyfob",
        managed_session_names: set[str] | None = None,
        dry_run: bool = False,
    ) -> dict:
        """Safely remove targeted profiles, deduplicate repeated sections, and prune dead sso-sessions.

        Creates timestamped 0600 backups of both ``~/.aws/config`` and
        ``~/.aws/credentials`` before writing any changes.
        """
        targets = {n.strip() for n in (remove_profiles or set()) if n and n.strip()}

        removed_config: set[str] = set()
        removed_creds: set[str] = set()
        deduped_config: set[str] = set()
        deduped_creds: set[str] = set()
        pruned_sessions: list[str] = []

        # --- Process ~/.aws/config ---
        config_changed = False
        new_config_text = ""
        if self.config_path.exists():
            orig_config = self.config_path.read_text(encoding="utf-8")
            blocks = _split_ini_blocks(orig_config, is_config=True)

            # Determine last occurrence index for deduplication (keeps newest/managed section).
            last_profile_idx: dict[str, int] = {}
            last_session_idx: dict[str, int] = {}
            for idx, b in enumerate(blocks):
                if b["type"] != "section":
                    continue
                if b["kind"] == "profile":
                    last_profile_idx[b["name"]] = idx
                elif b["kind"] == "sso-session":
                    last_session_idx[b["name"]] = idx

            kept_blocks: list[dict] = []
            for idx, b in enumerate(blocks):
                if b["type"] == "section" and b["kind"] == "profile":
                    if b["name"] in targets:
                        removed_config.add(b["name"])
                        continue
                    if deduplicate and idx != last_profile_idx.get(b["name"]):
                        deduped_config.add(b["name"])
                        continue
                elif b["type"] == "section" and b["kind"] == "sso-session":
                    if deduplicate and idx != last_session_idx.get(b["name"]):
                        continue
                kept_blocks.append(b)

            if prune_orphaned_sso_sessions:
                remaining_refs = {
                    b["kv"]["sso_session"]
                    for b in kept_blocks
                    if b["type"] == "section"
                    and b["kind"] == "profile"
                    and b["kv"].get("sso_session")
                }
                protected_sessions = set(managed_session_names or {managed_session_name})
                final_blocks: list[dict] = []
                for b in kept_blocks:
                    if (
                        b["type"] == "section"
                        and b["kind"] == "sso-session"
                        and b["name"] not in protected_sessions
                        and b["name"] not in remaining_refs
                    ):
                        pruned_sessions.append(b["name"])
                        continue
                    final_blocks.append(b)
                kept_blocks = final_blocks

            new_config_text = _render_ini_blocks(kept_blocks, strip_empty_wrappers=True)
            config_changed = new_config_text != orig_config

        # --- Process ~/.aws/credentials ---
        creds_changed = False
        new_creds_text = ""
        if self.credentials_path.exists():
            orig_creds = self.credentials_path.read_text(encoding="utf-8")
            blocks = _split_ini_blocks(orig_creds, is_config=False)

            last_cred_idx: dict[str, int] = {}
            for idx, b in enumerate(blocks):
                if b["type"] == "section" and b["kind"] == "profile":
                    last_cred_idx[b["name"]] = idx

            kept_cred_blocks: list[dict] = []
            for idx, b in enumerate(blocks):
                if b["type"] == "section" and b["kind"] == "profile":
                    if b["name"] in targets:
                        removed_creds.add(b["name"])
                        continue
                    if deduplicate and idx != last_cred_idx.get(b["name"]):
                        deduped_creds.add(b["name"])
                        continue
                kept_cred_blocks.append(b)

            new_creds_text = _render_ini_blocks(kept_cred_blocks, strip_empty_wrappers=False)
            creds_changed = new_creds_text != orig_creds

        config_backup = None
        creds_backup = None
        if not dry_run:
            if config_changed:
                backup = self.backup_config()
                config_backup = str(backup) if backup else None
                atomic_write(
                    self.config_path,
                    lambda f: f.write(new_config_text),
                    0o600,
                    secure_dir=True,
                )
            if creds_changed:
                backup = self.backup_credentials()
                creds_backup = str(backup) if backup else None
                atomic_write(
                    self.credentials_path,
                    lambda f: f.write(new_creds_text),
                    0o600,
                    secure_dir=True,
                )

        return {
            "removed_from_config": sorted(removed_config),
            "removed_from_credentials": sorted(removed_creds),
            "deduplicated_config": sorted(deduped_config),
            "deduplicated_credentials": sorted(deduped_creds),
            "pruned_sso_sessions": sorted(set(pruned_sessions)),
            "config_backup": config_backup,
            "credentials_backup": creds_backup,
            "changed": config_changed or creds_changed,
            "dry_run": dry_run,
        }

    def sync_default_credentials(
        self, creds: configparser.RawConfigParser, source_profile: str | None
    ) -> bool:
        """Mirror ``source_profile`` keys into ``[default]`` (or clear a keyfob-managed ``[default]``)."""
        if not source_profile:
            if creds.has_section("default") and creds.has_option(
                "default", "x_keyfob_default_source"
            ):
                creds.remove_section("default")
                return True
            return False

        if not creds.has_section(source_profile) or not creds.has_option(
            source_profile, "aws_access_key_id"
        ):
            return False

        if not creds.has_section("default"):
            creds.add_section("default")
        for key in (
            "aws_access_key_id",
            "aws_secret_access_key",
            "aws_session_token",
            "x_credentials_expiration",
        ):
            if creds.has_option(source_profile, key):
                creds.set("default", key, creds.get(source_profile, key))
            elif creds.has_option("default", key):
                creds.remove_option("default", key)
        creds.set("default", "x_keyfob_default_source", source_profile)
        return True

    def write_credentials(self, aws_credentials: configparser.RawConfigParser):
        try:
            self.backup_credentials()
        except OSError as e:
            log.warning("Failed to back up credentials: %s", e)

        atomic_write(self.credentials_path, lambda f: aws_credentials.write(f), 0o600, secure_dir=True)
        log.info("AWS credentials file updated.")
