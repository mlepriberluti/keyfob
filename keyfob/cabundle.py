"""Custom & corporate TLS CA bundle support.

Behind TLS-inspecting corporate proxies, botocore needs the corporate root CA
merged with standard public roots so both intercepted and direct AWS endpoints
validate cleanly without disabling TLS verification.
"""

import os
import tempfile
from dataclasses import dataclass
from pathlib import Path

from . import paths, tls
from .logger import log


@dataclass(frozen=True)
class TrustSource:
    """How TLS certificates will be verified for this run."""

    kind: str  # "explicit-bundle" | "combined-bundle" | "system-trust-store" | "certifi"
    bundle: str | None = None
    source_cert: str | None = None

    def describe(self) -> str:
        if self.kind == "combined-bundle":
            return f"combined CA bundle ({self.bundle}, source: {self.source_cert})"
        if self.kind == "explicit-bundle":
            return f"explicit CA bundle ({self.bundle})"
        if self.kind == "system-trust-store":
            return "system trust store (truststore injected)"
        return "certifi (botocore default)"


def get_or_create_combined_bundle(custom_bundle_path: Path) -> Path:
    """Merge a custom PEM certificate with standard roots from certifi."""
    if not custom_bundle_path.exists():
        return custom_bundle_path

    try:
        import certifi

        certifi_path = Path(certifi.where())
    except ImportError:
        return custom_bundle_path

    try:
        if custom_bundle_path.resolve() == certifi_path.resolve():
            return custom_bundle_path

        custom_bytes = custom_bundle_path.read_bytes()
        certifi_bytes = certifi_path.read_bytes()

        if certifi_bytes in custom_bytes:
            return custom_bundle_path

        state_dir = paths.state_dir()
        state_dir.mkdir(parents=True, exist_ok=True)
        combined_file = state_dir / "ca-bundle.pem"

        if combined_file.exists():
            combined_mtime = combined_file.stat().st_mtime
            if (
                combined_mtime >= custom_bundle_path.stat().st_mtime
                and combined_mtime >= certifi_path.stat().st_mtime
            ):
                return combined_file

        content = (
            certifi_bytes
            + b"\n\n# Custom CA bundle merged by keyfob\n"
            + custom_bytes
        )
        fd, tmp = tempfile.mkstemp(dir=state_dir, prefix=".ca-bundle.", suffix=".tmp")
        try:
            with os.fdopen(fd, "wb") as f:
                f.write(content)
                f.flush()
                os.fsync(f.fileno())
            os.replace(tmp, combined_file)
        except Exception:
            if os.path.exists(tmp):
                os.unlink(tmp)
            raise

        return combined_file
    except Exception as e:
        log.warning("Could not create combined CA bundle: %s. Using %s directly.", e, custom_bundle_path)
        return custom_bundle_path


def _resolve_bundle(
    config_path: Path | None = None,
    bundle_override: str | None = None,
    no_bundle: bool = False,
) -> str | None:
    """Resolve the CA bundle path from CLI flags, env, or ``accounts.yaml``.

    Precedence:
    1. ``no_bundle=True`` -> None (forces standard system/certifi trust)
    2. ``bundle_override`` -> explicit CLI ``--ca-bundle`` path
    3. ``AWS_CA_BUNDLE`` environment variable
    4. Optional ``ca_bundle`` key in ``accounts.yaml``
    """
    if no_bundle:
        return None

    if bundle_override:
        bundle = os.path.expandvars(os.path.expanduser(str(bundle_override)))
        if not os.path.exists(bundle):
            log.warning("Specified CA bundle %s does not exist.", bundle)
            return None
        return bundle

    if os.environ.get("AWS_CA_BUNDLE"):
        return os.environ["AWS_CA_BUNDLE"]

    if config_path is None or not config_path.exists():
        return None

    try:
        from ruamel.yaml import YAML

        with open(config_path) as handle:
            data = YAML(typ="safe").load(handle) or {}
        if not isinstance(data, dict):
            return None
        raw_bundle = data.get("ca_bundle")
    except Exception as e:  # noqa: BLE001 - never let config parsing break a renew
        log.warning("Could not read %s for ca_bundle: %s", config_path, e)
        return None

    if not raw_bundle:
        return None

    resolved = os.path.normpath(os.path.expandvars(os.path.expanduser(str(raw_bundle))))
    if not os.path.exists(resolved):
        log.debug("Configured CA bundle %s does not exist; ignoring.", resolved)
        return None
    return resolved


def configure_ca_bundle(
    config_path: Path | None = None,
    bundle_override: str | None = None,
    no_bundle: bool = False,
    combine_with_certifi: bool = True,
) -> TrustSource:
    """Decide and apply how TLS certificates are verified."""
    if no_bundle:
        os.environ.pop("AWS_CA_BUNDLE", None)
        if tls.truststore_is_injected():
            return TrustSource("system-trust-store")
        return TrustSource("certifi")

    raw_bundle = _resolve_bundle(
        config_path=config_path,
        bundle_override=bundle_override,
        no_bundle=no_bundle,
    )

    if raw_bundle:
        bundle_path = Path(raw_bundle)
        if combine_with_certifi:
            combined_path = get_or_create_combined_bundle(bundle_path)
            bundle_to_use = str(combined_path)
            kind = "combined-bundle" if str(combined_path) != raw_bundle else "explicit-bundle"
        else:
            bundle_to_use = raw_bundle
            kind = "explicit-bundle"

        os.environ["AWS_CA_BUNDLE"] = bundle_to_use
        if tls.extract_truststore():
            log.debug("Restored stock ssl so the configured CA bundle is honoured.")
        log.debug("Verifying TLS against %s (source: %s)", bundle_to_use, raw_bundle)
        return TrustSource(kind, bundle_to_use, raw_bundle)

    if tls.truststore_is_injected():
        return TrustSource("system-trust-store")
    return TrustSource("certifi")
