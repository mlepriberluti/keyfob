"""Multi-tenant SSO and global/per-tenant CA bundle tests."""

import json
import textwrap
from datetime import datetime, timedelta, timezone

import pytest

from keyfob import cli
from keyfob.awsfiles import AWSFilesManager
from keyfob.cabundle import resolve_trust_for_tenant
from keyfob.config import AccountsConfig, write_new_config
from keyfob.credentials import CredentialsManager
from keyfob.discover import read_discovery_cache, write_discovery_cache
from keyfob.errors import ExitCode, KeyfobError
from keyfob.sso import SSOSession


def _write_pem(path, marker: str):
    path.write_text(
        f"-----BEGIN CERTIFICATE-----\n{marker}\n-----END CERTIFICATE-----\n",
        encoding="utf-8",
    )
    return path


def test_multi_tenant_config_validation_and_scoping(tmp_path):
    cfg_path = tmp_path / "accounts.yaml"
    cfg_path.write_text(
        textwrap.dedent("""\
        ca_bundle: /tmp/global.pem
        tenants:
          work:
            sso_start_url: https://work.awsapps.com/start
            sso_region: eu-west-1
          personal:
            sso_start_url: https://personal.awsapps.com/start
            sso_region: us-east-1
            ca_bundle: false
          partner:
            sso_start_url: https://partner.awsapps.com/start
            sso_region: eu-central-1
            sso_session_name: partner-sso
            ca_bundle: /tmp/partner.pem
        default_profile: work-dev
        profiles:
          - profile: work-dev
            tenant: work
            account_id: "111111111111"
            role_name: PowerUserAccess
            enabled: true
          - profile: personal-lab
            tenant: personal
            account_id: "222222222222"
            role_name: AdministratorAccess
            enabled: true
        """)
    )

    cfg = AccountsConfig(cfg_path)
    assert cfg.is_multi_tenant is True
    assert [t.name for t in cfg.tenants] == ["work", "personal", "partner"]
    assert cfg.ca_bundle == "/tmp/global.pem"

    work = cfg.get_tenant("work")
    assert work.ca_bundle_mode == "inherit"
    assert work.sso_session_name == "keyfob-work"

    personal = cfg.get_tenant("personal")
    assert personal.ca_bundle_mode == "none"
    assert personal.ca_bundle is None

    partner = cfg.get_tenant("partner")
    assert partner.ca_bundle_mode == "custom"
    assert partner.ca_bundle == "/tmp/partner.pem"
    assert partner.sso_session_name == "partner-sso"

    assert [p["profile"] for p in cfg.get_profiles(tenant="work")] == ["work-dev"]
    assert [p["profile"] for p in cfg.get_profiles(tenant="personal")] == ["personal-lab"]

    # Missing tenant field on a profile in a multi-tenant config is rejected.
    bad_path = tmp_path / "bad.yaml"
    bad_path.write_text(
        textwrap.dedent("""\
        tenants:
          a:
            sso_start_url: https://a.awsapps.com/start
            sso_region: eu-west-1
          b:
            sso_start_url: https://b.awsapps.com/start
            sso_region: us-east-1
        profiles:
          - profile: orphan
            account_id: "111111111111"
            role_name: Role
        """)
    )
    with pytest.raises(KeyfobError) as exc:
        AccountsConfig(bad_path)
    assert exc.value.code == ExitCode.USAGE_ERROR
    assert "tenant" in str(exc.value)


def test_per_tenant_and_global_ca_bundle_resolution(tmp_path, monkeypatch):
    global_pem = _write_pem(tmp_path / "global.pem", "GLOBAL-CERT-MARKER")
    partner_pem = _write_pem(tmp_path / "partner.pem", "PARTNER-CERT-MARKER")
    override_pem = _write_pem(tmp_path / "override.pem", "OVERRIDE-CERT-MARKER")

    # 1. Tenant inherits global ca_bundle.
    t_inherit = resolve_trust_for_tenant(
        tenant_ca_bundle_mode="inherit",
        global_ca_bundle=str(global_pem),
    )
    assert t_inherit.kind == "combined-bundle"
    assert t_inherit.bundle is not None
    assert "GLOBAL-CERT-MARKER" in open(t_inherit.bundle).read()

    # 2. Tenant overrides with its own custom PEM (distinct combined file!).
    t_custom = resolve_trust_for_tenant(
        tenant_ca_bundle=str(partner_pem),
        tenant_ca_bundle_mode="custom",
        global_ca_bundle=str(global_pem),
    )
    assert t_custom.kind == "combined-bundle"
    assert t_custom.bundle != t_inherit.bundle
    assert "PARTNER-CERT-MARKER" in open(t_custom.bundle).read()
    assert "GLOBAL-CERT-MARKER" not in open(t_custom.bundle).read()

    # 3. Tenant opts out (ca_bundle: false) even when AWS_CA_BUNDLE & global are set.
    monkeypatch.setenv("AWS_CA_BUNDLE", str(global_pem))
    t_none = resolve_trust_for_tenant(
        tenant_ca_bundle_mode="none",
        global_ca_bundle=str(global_pem),
    )
    assert t_none.kind == "certifi"
    assert t_none.boto_verify is not False
    assert t_none.bundle != str(global_pem)
    assert "GLOBAL-CERT-MARKER" not in open(t_none.bundle).read()

    # 4. CLI --ca-bundle and --no-ca-bundle override everything.
    t_cli = resolve_trust_for_tenant(
        tenant_ca_bundle_mode="none",
        bundle_override=str(override_pem),
    )
    assert "OVERRIDE-CERT-MARKER" in open(t_cli.bundle).read()

    t_noca = resolve_trust_for_tenant(
        tenant_ca_bundle=str(partner_pem),
        tenant_ca_bundle_mode="custom",
        no_bundle=True,
    )
    assert t_noca.kind == "certifi"


def test_multi_tenant_aws_config_and_cleanup_protect_all_sessions(tmp_path):
    cfg_path = tmp_path / "accounts.yaml"
    write_new_config(
        path=cfg_path,
        tenants={
            "work": {"sso_start_url": "https://work.awsapps.com/start", "sso_region": "eu-west-1"},
            "personal": {
                "sso_start_url": "https://personal.awsapps.com/start",
                "sso_region": "us-east-1",
                "ca_bundle": False,
            },
        },
        profiles=[
            {"profile": "work-dev", "tenant": "work", "account_id": "111111111111", "role_name": "Dev"},
            {"profile": "lab", "tenant": "personal", "account_id": "222222222222", "role_name": "Admin"},
        ],
    )
    cfg = AccountsConfig(cfg_path)
    aws_mgr = AWSFilesManager(aws_dir=tmp_path / "aws")
    aws_mgr.update_config_tenants(cfg.tenants, cfg.get_profiles())

    written = aws_mgr.config_path.read_text()
    assert "[sso-session keyfob-work]" in written
    assert "[sso-session keyfob-personal]" in written
    assert "sso_session = keyfob-work" in written
    assert "sso_session = keyfob-personal" in written
    assert "region = us-east-1" in written

    # Cleanup protects BOTH managed sessions even if one has zero profiles left.
    audit = aws_mgr.inspect_aws_profiles(
        managed_profiles=cfg.get_profiles(),
        managed_session_names={t.sso_session_name for t in cfg.tenants},
    )
    assert audit["orphaned_sso_sessions"] == []


def test_multi_tenant_discovery_cache_keeps_both_tenants_warm():
    acct_a = [{"account_id": "111111111111", "account_name": "Work", "email_address": "", "roles": []}]
    acct_b = [{"account_id": "222222222222", "account_name": "Personal", "email_address": "", "roles": []}]

    write_discovery_cache("https://work.awsapps.com/start", "eu-west-1", acct_a)
    write_discovery_cache("https://personal.awsapps.com/start", "us-east-1", acct_b)

    hit_a = read_discovery_cache("https://work.awsapps.com/start", "eu-west-1")
    hit_b = read_discovery_cache("https://personal.awsapps.com/start", "us-east-1")
    assert hit_a is not None and hit_a[0] == acct_a
    assert hit_b is not None and hit_b[0] == acct_b


def test_cli_add_tenant_set_ca_bundle_and_remove_tenant(run_cli, tmp_config, tmp_path, fake_home):
    pem = _write_pem(tmp_path / "corp.pem", "CORP")
    new_profiles = tmp_path / "personal_profiles.json"
    new_profiles.write_text(
        json.dumps(
            [
                {
                    "profile": "personal-lab",
                    "account_id": "333333333333",
                    "role_name": "AdministratorAccess",
                    "enabled": True,
                }
            ]
        )
    )

    # Promote legacy single-tenant config by adding a second tenant.
    res = run_cli(
        "add-tenant",
        "--name",
        "personal",
        "--start-url",
        "https://personal.awsapps.com/start",
        "--region",
        "us-east-1",
        "--disable-ca-bundle",
        "--profiles-json",
        str(new_profiles),
        config=tmp_config,
    )
    assert res.returncode == ExitCode.SUCCESS, res.stderr

    cfg = AccountsConfig(tmp_config)
    assert [t.name for t in cfg.tenants] == ["default", "personal"]
    assert cfg.get_tenant("default").sso_session_name == "keyfob"
    assert cfg.get_tenant("personal").ca_bundle_mode == "none"
    assert [p["profile"] for p in cfg.get_profiles(tenant="personal")] == ["personal-lab"]
    assert [p["profile"] for p in cfg.get_profiles(tenant="default")] == ["alpha", "beta"]

    # Add another profile scoped to 'personal'.
    add_res = run_cli(
        "add-profile",
        "--name",
        "personal-dev",
        "--account-id",
        "444444444444",
        "--role",
        "PowerUserAccess",
        "--tenant",
        "personal",
        config=tmp_config,
    )
    assert add_res.returncode == ExitCode.SUCCESS, add_res.stderr
    assert [p["profile"] for p in AccountsConfig(tmp_config).get_profiles(tenant="personal")] == [
        "personal-lab",
        "personal-dev",
    ]

    # Set global CA bundle and per-tenant overrides.
    assert run_cli("set-ca-bundle", "--path", str(pem), config=tmp_config).returncode == 0
    assert AccountsConfig(tmp_config).ca_bundle == str(pem)

    assert (
        run_cli("set-ca-bundle", "--tenant", "personal", "--inherit", config=tmp_config).returncode
        == 0
    )
    assert AccountsConfig(tmp_config).get_tenant("personal").ca_bundle_mode == "inherit"

    assert (
        run_cli("set-ca-bundle", "--tenant", "personal", "--disable", config=tmp_config).returncode
        == 0
    )
    assert AccountsConfig(tmp_config).get_tenant("personal").ca_bundle_mode == "none"

    # Status JSON reports both tenants, global_ca_bundle, and per-profile tenant.
    st = run_cli("status", "--json", config=tmp_config)
    assert st.returncode == ExitCode.SUCCESS, st.stderr
    payload = json.loads(st.stdout)
    assert [t["name"] for t in payload["tenants"]] == ["default", "personal"]
    assert payload["global_ca_bundle"] == str(pem)
    by_name = {p["name"]: p for p in payload["profiles"]}
    assert by_name["alpha"]["tenant"] == "default"
    assert by_name["personal-lab"]["tenant"] == "personal"

    # Remove tenant 'personal' removes its profiles too.
    rm = run_cli("remove-tenant", "personal", config=tmp_config)
    assert rm.returncode == ExitCode.SUCCESS, rm.stderr
    final_cfg = AccountsConfig(tmp_config)
    assert [t.name for t in final_cfg.tenants] == ["default"]
    assert [p["profile"] for p in final_cfg.get_profiles()] == ["alpha", "beta"]

    # Refuses to remove the last remaining tenant.
    rm_last = run_cli("remove-tenant", "default", config=tmp_config)
    assert rm_last.returncode == ExitCode.USAGE_ERROR


def test_multi_tenant_renew_succeeds_for_valid_tenant_when_other_expired(
    tmp_path, write_sso_token, monkeypatch
):
    cfg_path = tmp_path / "accounts.yaml"
    write_new_config(
        path=cfg_path,
        tenants={
            "work": {"sso_start_url": "https://work.awsapps.com/start", "sso_region": "eu-west-1"},
            "personal": {
                "sso_start_url": "https://personal.awsapps.com/start",
                "sso_region": "us-east-1",
            },
        },
        profiles=[
            {"profile": "work-dev", "tenant": "work", "account_id": "111111111111", "role_name": "Dev", "enabled": True},
            {"profile": "lab", "tenant": "personal", "account_id": "222222222222", "role_name": "Admin", "enabled": True},
        ],
    )
    cfg = AccountsConfig(cfg_path)
    aws_mgr = AWSFilesManager(aws_dir=tmp_path / "aws")

    work_sso = SSOSession("https://work.awsapps.com/start", "eu-west-1", "keyfob-work")
    personal_sso = SSOSession("https://personal.awsapps.com/start", "us-east-1", "keyfob-personal")

    # Write a valid token ONLY for 'work' (matching session_name 'keyfob-work').
    future = (datetime.now(timezone.utc) + timedelta(hours=2)).isoformat().replace("+00:00", "Z")
    work_sso._write_token(
        {
            "startUrl": work_sso.start_url,
            "region": work_sso.region,
            "accessToken": "work-tok",
            "expiresAt": future,
        }
    )

    class _StubCreds(CredentialsManager):
        def fetch_all(self, profiles):
            return {
                p["profile"]: {
                    "accessKeyId": "ASIAWORK",
                    "secretAccessKey": "sec",
                    "sessionToken": "tok",
                    "expiration": 1_800_000_000_000,
                }
                for p in profiles
            }, {}

    class _Args:
        command = "renew"
        profile = None
        tenant = None
        dry_run = False
        non_interactive = True

    ctx = cli.Context(
        args=_Args(),
        config=cfg,
        sso=work_sso,
        aws_mgr=aws_mgr,
        cred_mgr=_StubCreds(work_sso),
        sso_by_tenant={"work": work_sso, "personal": personal_sso},
        cred_mgr_by_tenant={
            "work": _StubCreds(work_sso),
            "personal": _StubCreds(personal_sso),
        },
    )

    code = cli._cmd_renew(ctx)
    assert code == ExitCode.PARTIAL_SUCCESS
    creds = aws_mgr.read_credentials()
    assert creds.get("work-dev", "aws_access_key_id") == "ASIAWORK"
    assert not creds.has_section("lab")
