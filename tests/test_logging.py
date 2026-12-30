"""Log hygiene: valid JSON lines, private directories, and redaction."""

import json

import pytest

from keyfob import paths
from keyfob.logger import log, redact, setup_logging


@pytest.mark.parametrize(
    "raw, must_not_contain",
    [
        ("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCY", "wJalrXUtnFEMI"),
        ('"sessionToken": "FwoGZXIvYXdzEBYaDN0k2Q"', "FwoGZXIvYXdzEBYaDN0k2Q"),
        ("key AKIAIOSFODNN7EXAMPLE here", "AKIAIOSFODNN7EXAMPLE"),
        ("key ASIAIOSFODNN7EXAMPLE here", "ASIAIOSFODNN7EXAMPLE"),
        ("blob " + "Ab3/+xY" * 20, "Ab3/+xY" * 20),
    ],
)
def test_redaction_masks_credential_material(raw, must_not_contain):
    assert must_not_contain not in redact(raw)


def test_redaction_leaves_ordinary_text_alone():
    message = "Renewed 3/4 profiles. Profile staging failed: AccessDenied"
    assert redact(message) == message


def test_log_lines_are_valid_json(fake_home):
    setup_logging(verbose=True)
    log.info("plain")
    log.error('has "quotes" and a\nnewline and a backslash \\')
    try:
        raise ValueError('boom "x"')
    except ValueError:
        log.exception("with traceback")

    lines = [
        line for line in (paths.log_dir() / "keyfob.log").read_text().splitlines() if line.strip()
    ]
    assert lines
    for line in lines:
        json.loads(line)


def test_secrets_do_not_reach_log_file(fake_home):
    setup_logging(verbose=True)
    log.info("aws_secret_access_key = wJalrXUtnFEMI/K7MDENG/bPxRfiCY")
    assert "wJalrXUtnFEMI" not in (paths.log_dir() / "keyfob.log").read_text()


def test_log_directories_are_private(fake_home):
    setup_logging()
    assert (paths.log_dir().stat().st_mode & 0o077) == 0
    assert (paths.state_dir().stat().st_mode & 0o077) == 0


def test_existing_world_readable_log_dir_is_tightened(fake_home):
    import os

    state = paths.state_dir()
    log_directory = paths.log_dir()
    log_directory.mkdir(parents=True, exist_ok=True)
    os.chmod(state, 0o755)
    os.chmod(log_directory, 0o755)

    setup_logging()

    assert (log_directory.stat().st_mode & 0o077) == 0
    assert (state.stat().st_mode & 0o077) == 0
