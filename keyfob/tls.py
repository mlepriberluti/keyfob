"""TLS posture: refuse to fetch credentials over an unverified connection.

An unverified request is treated as a hard failure rather than a warning.
"""

import ssl
import warnings

from .logger import log


def truststore_is_injected() -> bool:
    """True when something has replaced ``ssl.SSLContext`` with truststore."""
    return "truststore" in type(ssl.create_default_context()).__module__


def extract_truststore() -> bool:
    """Restore stock ``ssl`` when an explicit custom CA bundle is configured."""
    if not truststore_is_injected():
        return False
    try:
        try:
            from pip._vendor import truststore as _truststore
        except ImportError:
            import truststore as _truststore  # type: ignore[no-redef]

        _truststore.extract_from_ssl()
        return True
    except Exception as e:  # noqa: BLE001 - never let this break a renew
        log.warning("Could not restore stock ssl (%s); continuing with truststore.", e)
        return False


def fail_closed_on_unverified_requests() -> None:
    """Promote urllib3's InsecureRequestWarning to an exception."""
    try:
        from urllib3.exceptions import InsecureRequestWarning
    except ImportError:
        return
    warnings.simplefilter("error", InsecureRequestWarning)
