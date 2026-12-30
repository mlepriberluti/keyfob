"""The Swift<->Python CLI contract and structural invariants."""

import json
import re
from pathlib import Path

from keyfob.errors import ExitCode

REPO = Path(__file__).resolve().parents[1]
CLI_SOURCE = REPO / "keyfob" / "cli.py"
SWIFT_SOURCE = REPO / "macos" / "Sources" / "KeyfobApp" / "KeyfobBackend.swift"


def declared_subcommands() -> set[str]:
    return set(re.findall(r"""add_parser\(\s*["']([\w-]+)""", CLI_SOURCE.read_text()))


def declared_flags() -> set[str]:
    source = CLI_SOURCE.read_text()
    flags: set[str] = set()
    for call in re.findall(r"add_argument\((.*?)\)", source, re.DOTALL):
        flags.update(re.findall(r"""["'](--[\w-]+)["']""", call))
    return flags


_STRING_LITERAL = re.compile(r'"([^"\\]*)"')


def _split_top_level(text: str) -> list[str]:
    parts, depth, current, in_string = [], 0, [], False
    for ch in text:
        if ch == '"':
            in_string = not in_string
        if not in_string:
            if ch in "([{":
                depth += 1
            elif ch in ")]}":
                depth -= 1
            elif ch == "," and depth == 0:
                parts.append("".join(current))
                current = []
                continue
        current.append(ch)
    parts.append("".join(current))
    return parts


def _resolve_elements(expr: str, source: str) -> list[str | None]:
    expr = expr.strip()

    if re.fullmatch(r"[A-Za-z_]\w*", expr):
        binding = re.search(rf"(?:let|var)\s+{re.escape(expr)}\s*=\s*\[([^\]]*)\]", source)
        if not binding:
            return []
        expr = "[" + binding.group(1) + "]"

    inner = expr.strip()
    if inner.startswith("["):
        inner = inner[1 : inner.rindex("]")] if "]" in inner else inner[1:]

    elements: list[str | None] = []
    for raw in _split_top_level(inner):
        raw = raw.strip()
        if not raw:
            continue
        literal = _STRING_LITERAL.fullmatch(raw)
        if literal:
            elements.append(literal.group(1))
            continue
        binding = re.search(
            rf"let\s+{re.escape(raw)}\s*=\s*[^\n]*?\?\s*\"([\w-]+)\"\s*:\s*\"([\w-]+)\"",
            source,
        )
        if binding:
            elements.append(binding.group(1))
            elements.append(binding.group(2))
            continue
        elements.append(None)
    return elements


def _head_candidates(elements: list[str | None]) -> list[str | None]:
    global_flags = declared_flags()
    index = 0
    while index < len(elements):
        item = elements[index]
        if item is not None and item.startswith("--") and item in global_flags:
            index += 1
            continue
        break

    candidates: list[str | None] = []
    for item in elements[index:]:
        if item is None or item.startswith("--"):
            break
        candidates.append(item)
    return candidates or [elements[index] if index < len(elements) else None]


def swift_invocations() -> list[list[str | None]]:
    source = SWIFT_SOURCE.read_text()
    invocations = []
    for match in re.finditer(r"runKeyfob\(\s*args:\s*", source):
        rest = source[match.end() :]
        if rest.lstrip().startswith("["):
            depth, end = 0, None
            for i, ch in enumerate(rest):
                if ch == "[":
                    depth += 1
                elif ch == "]":
                    depth -= 1
                    if depth == 0:
                        end = i + 1
                        break
            expr = rest[:end]
        else:
            identifier = re.match(r"[A-Za-z_]\w*", rest.lstrip())
            if identifier is None:
                raise AssertionError(f"unparseable runKeyfob call site near: {rest[:80]!r}")
            expr = identifier.group(0)
        invocations.append(_resolve_elements(expr, source))
    return invocations


def test_swift_call_sites_are_all_resolvable():
    expected = len(re.findall(r"runKeyfob\(\s*args:", SWIFT_SOURCE.read_text()))
    assert expected > 0
    resolved = swift_invocations()
    assert len(resolved) == expected
    assert all(elements for elements in resolved)


def test_swift_sends_only_declared_subcommands():
    known = declared_subcommands()
    offenders = [
        (elements, candidate)
        for elements in swift_invocations()
        for candidate in _head_candidates(elements)
        if candidate is None or candidate not in known
    ]
    assert not offenders, f"Swift sends unknown subcommands: {offenders}"


def test_swift_sends_only_declared_flags():
    known = declared_flags()
    offenders = [
        (elements, item)
        for elements in swift_invocations()
        for item in elements
        if item is not None and item.startswith("--") and item not in known
    ]
    assert not offenders, f"Swift sends undeclared flags: {offenders}"


def test_every_declared_subcommand_has_a_handler():
    from keyfob import cli

    assert set(cli.HANDLERS) == declared_subcommands()


def test_bare_and_unknown_invocations_are_usage_errors(run_cli):
    assert run_cli().returncode == ExitCode.USAGE_ERROR
    assert run_cli("renew", "--no-such-flag").returncode == ExitCode.USAGE_ERROR
    assert run_cli("no-such-command").returncode == ExitCode.USAGE_ERROR


def test_help_and_version_exit_zero(run_cli):
    assert run_cli("--help").returncode == 0
    assert run_cli("--version").returncode == 0


def test_renew_profile_filtering(run_cli):
    result = run_cli("renew", "--profile", "beta", "--dry-run")
    assert result.returncode == 0, result.stderr
    assert "beta" in result.stderr
    assert "alpha" not in result.stderr

    bad = run_cli("renew", "--profile", "nope", "--dry-run")
    assert bad.returncode == ExitCode.USAGE_ERROR


def test_exit_codes_are_unique():
    values = [member.value for member in ExitCode]
    assert len(values) == len(set(values))


def test_status_json_matches_swift_decoder(run_cli):
    result = run_cli("status", "--json")
    assert result.returncode == 0, result.stderr
    payload = json.loads(result.stdout)
    assert set(payload) >= {"sso", "profiles"}
    assert set(payload["sso"]) >= {"start_url", "region", "valid", "expires_at"}
    for profile in payload["profiles"]:
        assert set(profile) >= {
            "name",
            "account_id",
            "role_name",
            "enabled",
            "credentials_expiration",
        }
        assert isinstance(profile["account_id"], str)


def test_doctor_json_matches_swift_decoder(run_cli):
    result = run_cli("doctor", "--json")
    assert result.returncode in (ExitCode.SUCCESS, ExitCode.FAILURE), result.stderr
    payload = json.loads(result.stdout)
    assert isinstance(payload["ok"], bool)
    assert isinstance(payload["checks"], list) and len(payload["checks"]) > 0
    for check in payload["checks"]:
        assert set(check) == {"name", "ok", "fatal", "detail"}


def test_dry_run_makes_no_changes(run_cli, tmp_config, fake_home):
    before = tmp_config.read_text()
    result = run_cli("renew", "--dry-run")

    assert result.returncode == 0, result.stderr
    assert tmp_config.read_text() == before
    assert not (fake_home / ".aws" / "credentials").exists()
    assert not (fake_home / ".aws" / "config").exists()
    assert result.stdout == ""
    assert "alpha" in result.stderr
    assert "beta" not in result.stderr
