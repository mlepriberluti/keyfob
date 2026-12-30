import json
import logging
import logging.handlers
import os
import re

from . import paths

#: Patterns whose matches are replaced wholesale before hitting disk or stderr.
_REDACTIONS = (
    # key=value / key: value forms
    re.compile(r"(?i)((?:access|secret|session)[-_ ]?(?:key|token)[^\n]{0,12}[=:]\s*)(\S+)"),
    # AWS access key IDs, long-lived (AKIA) and temporary (ASIA)
    re.compile(r"(?<![A-Z0-9])((?:AKIA|ASIA)[0-9A-Z]{16})(?![A-Z0-9])"),
    # Bare opaque blobs: session tokens are hundreds of base64 chars
    re.compile(r"(?<![A-Za-z0-9/+=])([A-Za-z0-9/+=]{64,})(?![A-Za-z0-9/+=])"),
)

_MASK = "<<redacted>>"


def redact(text: str) -> str:
    """Mask credential material. Pure, so Swift can mirror it and tests can assert it."""
    text = _REDACTIONS[0].sub(lambda m: f"{m.group(1)}{_MASK}", text)
    text = _REDACTIONS[1].sub(_MASK, text)
    text = _REDACTIONS[2].sub(_MASK, text)
    return text


class RedactingFilter(logging.Filter):
    def filter(self, record):
        record.msg = redact(record.getMessage())
        record.args = ()
        return True


class JSONFormatter(logging.Formatter):
    """One JSON object per line, escaped via json.dumps."""

    def format(self, record: logging.LogRecord) -> str:
        payload = {
            "time": self.formatTime(record),
            "level": record.levelname,
            "logger": record.name,
            "message": record.getMessage(),
        }
        if record.exc_info:
            payload["exception"] = redact(self.formatException(record.exc_info))
        return json.dumps(payload)


def _ensure_private_dir(path):
    """Create ``path`` 0700 and tighten it if it already exists."""
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    for component in (path, path.parent):
        try:
            os.chmod(component, 0o700)
        except OSError:
            break


def setup_logging(verbose: bool = False):
    log_dir = paths.log_dir()
    _ensure_private_dir(log_dir)
    log_file = log_dir / "keyfob.log"

    logger = logging.getLogger("keyfob")
    logger.setLevel(logging.DEBUG)
    logger.handlers.clear()

    fh = logging.handlers.RotatingFileHandler(log_file, maxBytes=5 * 1024 * 1024, backupCount=3)
    fh.setLevel(logging.DEBUG)
    fh.setFormatter(JSONFormatter())
    fh.addFilter(RedactingFilter())
    logger.addHandler(fh)
    try:
        os.chmod(log_file, 0o600)
    except OSError:
        pass

    # stderr, never stdout: stdout is reserved for structured JSON output.
    ch = logging.StreamHandler()
    ch.setLevel(logging.DEBUG if verbose else logging.INFO)
    ch.setFormatter(logging.Formatter("%(message)s"))
    ch.addFilter(RedactingFilter())
    logger.addHandler(ch)

    logging.captureWarnings(True)
    warnings_logger = logging.getLogger("py.warnings")
    warnings_logger.handlers.clear()
    warnings_logger.propagate = False
    for handler in (fh, ch):
        warnings_logger.addHandler(handler)

    return logger


log = logging.getLogger("keyfob")
