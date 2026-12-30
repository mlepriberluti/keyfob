"""TLS posture: per-thread clients, fail-closed warnings, and custom CA bundles."""

import concurrent.futures
import os
import ssl
import threading
import warnings
from pathlib import Path

import pytest
from urllib3.exceptions import InsecureRequestWarning

from keyfob import tls
from keyfob.cabundle import configure_ca_bundle, get_or_create_combined_bundle
from keyfob.credentials import CredentialsManager


@pytest.fixture(autouse=True)
def _restore_global_tls_state():
    was_injected = tls.truststore_is_injected()
    saved_filters = warnings.filters[:]
    try:
        yield
    finally:
        warnings.filters[:] = saved_filters
        if was_injected and not tls.truststore_is_injected():
            try:
                from pip._vendor import truststore
            except ImportError:  # pragma: no cover
                truststore = None
            if truststore is not None:
                truststore.inject_into_ssl()


class _RecordingSSO:
    def __init__(self):
        self.clients = []
        self.threads = []
        self.lock = threading.Lock()

    def is_token_valid(self):
        return True

    def get_token_path(self):
        raise AssertionError("should not be reached")

    def get_sso_client(self):
        with self.lock:
            client = object()
            self.clients.append(client)
            self.threads.append(threading.get_ident())
            return client


def _profiles(n):
    return [
        {"profile": f"p{i}", "account_id": f"{i:012d}", "role_name": "Role"}
        for i in range(n)
    ]


def test_each_worker_thread_gets_its_own_client(monkeypatch):
    sso = _RecordingSSO()
    manager = CredentialsManager(sso)
    monkeypatch.setattr(manager, "get_access_token", lambda: "token")

    seen_by_thread = {}
    lock = threading.Lock()

    def fake_fetch(client, token, account_id, role_name):
        with lock:
            seen_by_thread.setdefault(threading.get_ident(), set()).add(id(client))
        return {
            "accessKeyId": "A",
            "secretAccessKey": "S",
            "sessionToken": "T",
            "expiration": 1_800_000_000_000,
        }

    monkeypatch.setattr("keyfob.credentials.fetch_role_credentials", fake_fetch)

    results, errors = manager.fetch_all(_profiles(12))
    assert len(results) == 12 and not errors

    all_ids = [i for ids in seen_by_thread.values() for i in ids]
    assert len(all_ids) == len(set(all_ids))
    assert all(len(ids) == 1 for ids in seen_by_thread.values())


def test_client_count_is_bounded_by_worker_count(monkeypatch):
    sso = _RecordingSSO()
    manager = CredentialsManager(sso)
    monkeypatch.setattr(manager, "get_access_token", lambda: "token")
    monkeypatch.setattr(
        "keyfob.credentials.fetch_role_credentials",
        lambda *a: {
            "accessKeyId": "A",
            "secretAccessKey": "S",
            "sessionToken": "T",
            "expiration": 1_800_000_000_000,
        },
    )

    manager.fetch_all(_profiles(12))
    assert len(sso.clients) <= 5


def test_insecure_request_warning_is_promoted_to_an_error():
    original = warnings.filters[:]
    try:
        tls.fail_closed_on_unverified_requests()
        with pytest.raises(InsecureRequestWarning):
            warnings.warn("unverified", InsecureRequestWarning, stacklevel=1)
    finally:
        warnings.filters[:] = original


def test_fail_closed_does_not_silence_warning():
    original = warnings.filters[:]
    try:
        tls.fail_closed_on_unverified_requests()
        assert not any(
            action == "ignore" and category is InsecureRequestWarning
            for action, _, category, _, _ in warnings.filters
        )
    finally:
        warnings.filters[:] = original


def test_no_bundle_configured_leaves_truststore_alone(tmp_path, monkeypatch):
    monkeypatch.delenv("AWS_CA_BUNDLE", raising=False)
    empty = tmp_path / "accounts.yaml"
    empty.write_text("sso_start_url: https://example.awsapps.com/start\nsso_region: eu-west-1\nprofiles: []\n")

    trust = configure_ca_bundle(empty)
    assert trust.kind in {"system-trust-store", "certifi"}
    assert "AWS_CA_BUNDLE" not in os.environ


def test_configured_bundle_in_accounts_yaml_is_applied(tmp_path, monkeypatch):
    monkeypatch.delenv("AWS_CA_BUNDLE", raising=False)
    pem = tmp_path / "corp.pem"
    pem.write_text("-----BEGIN CERTIFICATE-----\nnot-a-real-cert\n-----END CERTIFICATE-----\n")
    config = tmp_path / "accounts.yaml"
    config.write_text(f'ca_bundle: "{pem.as_posix()}"\n')

    trust = configure_ca_bundle(config)

    assert trust.kind in {"explicit-bundle", "combined-bundle"}
    assert trust.source_cert == str(pem)
    assert "AWS_CA_BUNDLE" in os.environ
    assert not tls.truststore_is_injected()
    assert "truststore" not in type(ssl.create_default_context()).__module__


def test_existing_env_bundle_wins_over_config(tmp_path, monkeypatch):
    pem = tmp_path / "operator.pem"
    pem.write_text("x")
    monkeypatch.setenv("AWS_CA_BUNDLE", str(pem))
    config = tmp_path / "accounts.yaml"
    config.write_text('ca_bundle: "/nonexistent/other.pem"\n')

    assert configure_ca_bundle(config).source_cert == str(pem)


def test_missing_bundle_path_is_ignored_not_fatal(tmp_path, monkeypatch):
    monkeypatch.delenv("AWS_CA_BUNDLE", raising=False)
    config = tmp_path / "accounts.yaml"
    config.write_text('ca_bundle: "/nonexistent/path/does_not_exist.pem"\n')

    trust = configure_ca_bundle(config)
    assert trust.kind in {"system-trust-store", "certifi"}


def test_no_bundle_flag_overrides_configured_bundle(tmp_path, monkeypatch):
    pem = tmp_path / "corp.pem"
    pem.write_text("cert")
    config = tmp_path / "accounts.yaml"
    config.write_text(f'ca_bundle: "{pem.as_posix()}"\n')
    monkeypatch.setenv("AWS_CA_BUNDLE", str(pem))

    trust = configure_ca_bundle(config, no_bundle=True)
    assert trust.kind in {"system-trust-store", "certifi"}
    assert "AWS_CA_BUNDLE" not in os.environ


def test_cli_bundle_override_wins(tmp_path, monkeypatch):
    env_pem = tmp_path / "env.pem"
    env_pem.write_text("env")
    cli_pem = tmp_path / "cli.pem"
    cli_pem.write_text("cli")
    monkeypatch.setenv("AWS_CA_BUNDLE", str(env_pem))

    trust = configure_ca_bundle(bundle_override=str(cli_pem))
    assert trust.source_cert == str(cli_pem)
    assert "AWS_CA_BUNDLE" in os.environ


def test_combined_bundle_includes_roots_and_custom_cert(tmp_path):
    import certifi

    custom_pem = tmp_path / "custom.pem"
    custom_pem.write_text("-----BEGIN CERTIFICATE-----\nTEST_CUSTOM_CERT\n-----END CERTIFICATE-----\n")

    combined = get_or_create_combined_bundle(custom_pem)
    assert combined.exists()

    combined_text = combined.read_text(errors="ignore")
    assert "TEST_CUSTOM_CERT" in combined_text
    certifi_text = Path(certifi.where()).read_text(errors="ignore")
    first_block = certifi_text.strip().split("-----END CERTIFICATE-----")[0]
    assert first_block in combined_text


@pytest.mark.network
def test_concurrent_path_rejects_bad_certificates():
    import boto3
    from botocore import UNSIGNED
    from botocore.config import Config

    tls.fail_closed_on_unverified_requests()
    state = threading.local()

    def attempt(endpoint):
        client = getattr(state, "client", None)
        if client is None:
            client = boto3.client(
                "sso",
                region_name="eu-west-1",
                endpoint_url=endpoint,
                config=Config(
                    signature_version=UNSIGNED,
                    retries={"max_attempts": 1, "mode": "standard"},
                ),
            )
            state.client = client
        try:
            client.get_role_credentials(roleName="R", accountId="1", accessToken="t")
            return "ACCEPTED"
        except Exception as e:
            return type(e).__name__

    for host in ("expired", "self-signed", "wrong.host"):
        endpoint = f"https://{host}.badssl.com"
        with concurrent.futures.ThreadPoolExecutor(max_workers=5) as pool:
            outcomes = set(pool.map(lambda _, e=endpoint: attempt(e), range(5)))
        assert "ACCEPTED" not in outcomes
        assert "ClientError" not in outcomes
