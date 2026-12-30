"""Custom & corporate TLS CA bundle support (global or per-tenant).

Behind TLS-inspecting corporate proxies, botocore needs the corporate root CA
merged with standard public roots so both intercepted and direct AWS endpoints
validate cleanly without disabling TLS verification.

In multi-tenant configurations, each tenant may inherit the global ``ca_bundle``,
specify its own ``ca_bundle`` PEM path, or set ``ca_bundle: false`` to force
standard public roots for that tenant even when a global bundle is configured.
"""

import hashlib
import os
import tempfile
from dataclasses import dataclass
from pathlib import Path

from . import paths, tls
from .logger import log


@dataclass(frozen=True)
class TrustSource:
    """How TLS certificates will be verified for a run or tenant."""

    kind: str  # "explicit-bundle" | "combined-bundle" | "system-trust-store" | "certifi"
    bundle: str | None = None
    source_cert: str | None = None

    @property
    def boto_verify(self) -> str | bool:
        """Value suitable for ``boto3.client(..., verify=...)``.

        Always enforces full TLS verification (never returns ``False``).
        When ``bundle`` is set, passes that path directly so multiple tenants
        can use different CA bundles concurrently within one process.
        """
        if self.bundle:
            return self.bundle
        return True

    def describe(self) -> str:
        if self.kind == "combined-bundle":
            return f"combined CA bundle ({self.bundle}, source: {self.source_cert})"
        if self.kind == "explicit-bundle":
            return f"explicit CA bundle ({self.bundle})"
        if self.kind == "system-trust-store":
            return "system trust store (truststore injected)"
        return "certifi (botocore default)"


def get_or_create_combined_bundle(custom_bundle_path: Path) -> Path:
    """Merge a custom PEM certificate with standard roots from certifi.

    Each distinct source bundle path gets its own cached combined file so
    multiple tenants with different corporate roots never overwrite each other.
    """
    if not custom_bundle_path.exists():
        return custom_bundle_path

    try:
        import certifi

        certifi_path = Path(certifi.where())
    except ImportError:
        return custom_bundle_path

    try:
        resolved_custom = custom_bundle_path.resolve()
        if resolved_custom == certifi_path.resolve():
            return custom_bundle_path

        custom_bytes = custom_bundle_path.read_bytes()
        certifi_bytes = certifi_path.read_bytes()

        if certifi_bytes in custom_bytes:
            return custom_bundle_path

        state_dir = paths.state_dir()
        state_dir.mkdir(parents=True, exist_ok=True)
        digest = hashlib.sha256(str(resolved_custom).encode("utf-8")).hexdigest()[:12]
        combined_file = state_dir / f"ca-bundle-{digest}.pem"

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
        log.warning(
            "Could not create combined CA bundle: %s. Using %s directly.", e, custom_bundle_path
        )
        return custom_bundle_path


def _expand_existing_path(raw_path: str | None, warn_missing: bool = False) -> str | None:
    if not raw_path:
        return None
    resolved = os.path.normpath(os.path.expandvars(os.path.expanduser(str(raw_path))))
    if not os.path.exists(resolved):
        if warn_missing:
            log.warning("Specified CA bundle %s does not exist.", resolved)
        else:
            log.debug("Configured CA bundle %s does not exist; ignoring.", resolved)
        return None
    return resolved


def _resolve_bundle(
    config_path: Path | None = None,
    bundle_override: str | None = None,
    no_bundle: bool = False,
) -> str | None:
    """Resolve the global CA bundle path from CLI flags, env, or ``accounts.yaml``.

    Precedence:
    1. ``no_bundle=True`` -> None (forces standard system/certifi trust)
    2. ``bundle_override`` -> explicit CLI ``--ca-bundle`` path
    3. ``AWS_CA_BUNDLE`` environment variable
    4. Optional global ``ca_bundle`` key in ``accounts.yaml``
    """
    if no_bundle:
        return None

    if bundle_override:
        return _expand_existing_path(bundle_override, warn_missing=True)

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

    return _expand_existing_path(raw_bundle, warn_missing=False)


def _trust_for_raw_bundle(raw_bundle: str, combine_with_certifi: bool = True) -> TrustSource:
    bundle_path = Path(raw_bundle)
    if combine_with_certifi:
        combined_path = get_or_create_combined_bundle(bundle_path)
        bundle_to_use = str(combined_path)
        kind = "combined-bundle" if str(combined_path) != raw_bundle else "explicit-bundle"
    else:
        bundle_to_use = raw_bundle
        kind = "explicit-bundle"
    return TrustSource(kind, bundle_to_use, raw_bundle)


def _certifi_bundle_path() -> str | None:
    try:
        import certifi

        return str(certifi.where())
    except ImportError:
        return None


def resolve_trust_for_tenant(
    *,
    tenant_ca_bundle: str | None = None,
    tenant_ca_bundle_mode: str = "inherit",
    global_ca_bundle: str | None = None,
    bundle_override: str | None = None,
    no_bundle: bool = False,
    combine_with_certifi: bool = True,
) -> TrustSource:
    """Resolve the TLS trust source for a single tenant.

    Precedence:
    1. CLI ``--no-ca-bundle`` -> standard public roots
    2. CLI ``--ca-bundle PATH`` -> that bundle (merged with certifi)
    3. Tenant ``ca_bundle: false`` (``mode == "none"``) -> standard public roots
       (explicitly overrides any global ``ca_bundle`` or ``AWS_CA_BUNDLE``)
    4. Tenant ``ca_bundle: /path/to/pem`` (``mode == "custom"``) -> tenant bundle
    5. ``AWS_CA_BUNDLE`` environment variable -> env bundle
    6. Global ``ca_bundle`` in ``accounts.yaml`` -> global bundle
    7. System trust store (if injected) or certifi default
    """
    if no_bundle:
        return TrustSource("certifi", bundle=_certifi_bundle_path())

    if bundle_override:
        resolved = _expand_existing_path(bundle_override, warn_missing=True)
        if resolved:
            return _trust_for_raw_bundle(resolved, combine_with_certifi=combine_with_certifi)

    if tenant_ca_bundle_mode == "none":
        # Explicitly pass certifi's CA bundle so an ambient AWS_CA_BUNDLE env var
        # does not bleed onto a tenant that opted out of the global custom CA.
        return TrustSource("certifi", bundle=_certifi_bundle_path())

    if tenant_ca_bundle_mode == "custom" and tenant_ca_bundle:
        resolved = _expand_existing_path(tenant_ca_bundle, warn_missing=True)
        if resolved:
            if tls.extract_truststore():
                log.debug("Restored stock ssl so the per-tenant CA bundle is honoured.")
            return _trust_for_raw_bundle(resolved, combine_with_certifi=combine_with_certifi)

    env_bundle = os.environ.get("AWS_CA_BUNDLE")
    if env_bundle:
        return _trust_for_raw_bundle(env_bundle, combine_with_certifi=combine_with_certifi)

    if global_ca_bundle:
        resolved = _expand_existing_path(global_ca_bundle, warn_missing=False)
        if resolved:
            if tls.extract_truststore():
                log.debug("Restored stock ssl so the configured CA bundle is honoured.")
            return _trust_for_raw_bundle(resolved, combine_with_certifi=combine_with_certifi)

    if tls.truststore_is_injected():
        return TrustSource("system-trust-store")
    return TrustSource("certifi")


def configure_ca_bundle(
    config_path: Path | None = None,
    bundle_override: str | None = None,
    no_bundle: bool = False,
    combine_with_certifi: bool = True,
) -> TrustSource:
    """Decide and apply global TLS verification defaults for this process."""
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
        trust = _trust_for_raw_bundle(raw_bundle, combine_with_certifi=combine_with_certifi)
        assert trust.bundle is not None
        os.environ["AWS_CA_BUNDLE"] = trust.bundle
        if tls.extract_truststore():
            log.debug("Restored stock ssl so the configured CA bundle is honoured.")
        log.debug("Verifying TLS against %s (source: %s)", trust.bundle, raw_bundle)
        return trust

    if tls.truststore_is_injected():
        return TrustSource("system-trust-store")
    return TrustSource("certifi")
