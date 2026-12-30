"""Tests for inspecting and cleaning unmanaged, duplicate, and orphaned AWS CLI profiles."""

import json
import textwrap

from keyfob.awsfiles import AWSFilesManager
from keyfob.config import AccountsConfig
from keyfob.errors import ExitCode

SAMPLE_CONFIG = textwrap.dedent("""\
    # Personal default settings
    [default]
    region = eu-west-1

    # Hand-crafted profile
    [profile personal-lab]
    region = us-east-1
    output = json

    [profile dup-section]
    region = us-west-1

    [profile dup-section]
    region = us-west-2

    # >>> legacy managed >>>
    # Old tool managed block

    [sso-session legacy]
    sso_start_url = https://example.awsapps.com/start
    sso_region = eu-west-1

    [profile legacy-alpha]
    sso_session = legacy
    sso_account_id = 111111111111
    sso_role_name = PowerUserAccess
    region = eu-west-1

    # <<< legacy managed <<<

    # >>> keyfob managed >>>
    # This block is managed by keyfob. Manual edits inside it will be overwritten.

    [sso-session keyfob]
    sso_start_url = https://example.awsapps.com/start
    sso_region = eu-west-1
    sso_registration_scopes = sso:account:access

    [profile alpha]
    sso_session = keyfob
    sso_account_id = 111111111111
    sso_role_name = PowerUserAccess
    region = eu-west-1

    # <<< keyfob managed <<<
""")

SAMPLE_CREDENTIALS = textwrap.dedent("""\
    [legacy-alpha]
    aws_access_key_id = ASIALEGACY
    aws_secret_access_key = secret

    [dup-section]
    aws_access_key_id = ASIAOLD
    aws_secret_access_key = old

    [dup-section]
    aws_access_key_id = ASIANEW
    aws_secret_access_key = new

    [alpha]
    aws_access_key_id = ASIAALPHA
    aws_secret_access_key = secret
    x_credentials_expiration = 2026-12-30T20:00:00Z

    [default]
    aws_access_key_id = ASIAALPHA
    aws_secret_access_key = secret
    x_keyfob_default_source = alpha
""")


def _seed_aws_files(fake_home):
    aws_dir = fake_home / ".aws"
    aws_dir.mkdir(parents=True, exist_ok=True)
    (aws_dir / "config").write_text(SAMPLE_CONFIG)
    (aws_dir / "credentials").write_text(SAMPLE_CREDENTIALS)
    return AWSFilesManager(aws_dir=aws_dir)


def test_inspect_detects_unmanaged_duplicates_and_repeated_sections(run_cli, tmp_config, fake_home):
    _seed_aws_files(fake_home)

    res = run_cli("--non-interactive", "cleanup", "--list", "--json", config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    report = json.loads(res.stdout)

    by_name = {p["name"]: p for p in report["profiles"]}
    assert by_name["alpha"]["managed"] is True
    assert by_name["default"]["managed"] is True
    assert by_name["default"]["managed_default_source"] == "alpha"

    assert by_name["legacy-alpha"]["managed"] is False
    assert by_name["legacy-alpha"]["duplicate_of"] == "alpha"
    assert by_name["legacy-alpha"]["in_config"] is True
    assert by_name["legacy-alpha"]["in_credentials"] is True

    assert by_name["personal-lab"]["managed"] is False
    assert by_name["personal-lab"]["duplicate_of"] is None
    assert by_name["personal-lab"]["in_config"] is True
    assert by_name["personal-lab"]["in_credentials"] is False

    assert by_name["dup-section"]["duplicate_section"] is True
    assert by_name["dup-section"]["config_occurrences"] == 2
    assert by_name["dup-section"]["credentials_occurrences"] == 2


def test_cleanup_duplicates_removes_dupes_deduplicates_prunes_session_and_backs_up(
    run_cli, tmp_config, fake_home
):
    aws_mgr = _seed_aws_files(fake_home)

    res = run_cli("--non-interactive", "cleanup", "--duplicates", "--yes", "--json", config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    summary = json.loads(res.stdout)

    assert summary["changed"] is True
    assert summary["removed_from_config"] == ["legacy-alpha"]
    assert summary["removed_from_credentials"] == ["legacy-alpha"]
    assert summary["deduplicated_config"] == ["dup-section"]
    assert summary["deduplicated_credentials"] == ["dup-section"]
    assert summary["pruned_sso_sessions"] == ["legacy"]
    assert summary["config_backup"] is not None
    assert summary["credentials_backup"] is not None

    cfg_text = aws_mgr.config_path.read_text()
    creds_text = aws_mgr.credentials_path.read_text()

    # Legacy duplicate, orphaned session, and empty legacy wrapper are all gone.
    assert "[profile legacy-alpha]" not in cfg_text
    assert "[sso-session legacy]" not in cfg_text
    assert "# >>> legacy managed >>>" not in cfg_text
    assert "[legacy-alpha]" not in creds_text

    # Personal unmanaged profile + comments, [default], and keyfob managed block are intact.
    assert "# Hand-crafted profile" in cfg_text
    assert "[profile personal-lab]" in cfg_text
    assert "[default]" in cfg_text
    assert "# >>> keyfob managed >>>" in cfg_text
    assert "[profile alpha]" in cfg_text

    # Repeated section kept the newest occurrence only.
    assert cfg_text.count("[profile dup-section]") == 1
    assert "us-west-2" in cfg_text
    assert "us-west-1" not in cfg_text
    assert creds_text.count("[dup-section]") == 1
    assert "ASIANEW" in creds_text
    assert "ASIAOLD" not in creds_text

    # Backups exist at 0600 inside ~/.keyfob/backups.
    backups = list((fake_home / ".keyfob" / "backups").glob("*.bak"))
    assert len(backups) == 2
    assert all((b.stat().st_mode & 0o077) == 0 for b in backups)


def test_cleanup_unmanaged_preserves_default_and_explicit_remove_works(
    run_cli, tmp_config, fake_home
):
    aws_mgr = _seed_aws_files(fake_home)

    res = run_cli("--non-interactive", "cleanup", "--unmanaged", "--yes", "--json", config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    summary = json.loads(res.stdout)

    assert set(summary["removed_from_config"]) == {"dup-section", "legacy-alpha", "personal-lab"}
    assert "[default]" in aws_mgr.config_path.read_text()
    assert "[profile alpha]" in aws_mgr.config_path.read_text()

    # Explicitly removing default removes it from both files.
    rm_default = run_cli("--non-interactive", "cleanup", "--remove", "default", "--yes", config=tmp_config)
    assert rm_default.returncode == ExitCode.SUCCESS, rm_default.stderr
    assert "[default]" not in aws_mgr.config_path.read_text()
    assert "[default]" not in aws_mgr.credentials_path.read_text()


def test_cleanup_dry_run_and_non_interactive_yes_guard(run_cli, tmp_config, fake_home):
    aws_mgr = _seed_aws_files(fake_home)
    orig_cfg = aws_mgr.config_path.read_text()
    orig_creds = aws_mgr.credentials_path.read_text()

    guard = run_cli("--non-interactive", "cleanup", "--unmanaged", config=tmp_config)
    assert guard.returncode == ExitCode.USAGE_ERROR

    dry = run_cli("--non-interactive", "cleanup", "--unmanaged", "--dry-run", "--json", config=tmp_config)
    assert dry.returncode == ExitCode.SUCCESS, dry.stderr
    payload = json.loads(dry.stdout)
    assert payload["dry_run"] is True
    assert payload["changed"] is True
    assert aws_mgr.config_path.read_text() == orig_cfg
    assert aws_mgr.credentials_path.read_text() == orig_creds
    assert not (fake_home / ".keyfob" / "backups").exists()


def test_cleanup_list_works_without_accounts_yaml(run_cli, tmp_path, fake_home):
    _seed_aws_files(fake_home)
    missing_cfg = tmp_path / "does-not-exist.yaml"

    res = run_cli("--non-interactive", "cleanup", "--list", "--json", config=missing_cfg)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    report = json.loads(res.stdout)
    assert len(report["profiles"]) >= 4


def test_awsfiles_inspect_and_cleanup_in_process(tmp_path):
    """Direct in-process exercise of AWSFilesManager inspection, deduplication, and backup."""
    aws_dir = tmp_path / "aws"
    aws_dir.mkdir(parents=True)
    (aws_dir / "config").write_text(SAMPLE_CONFIG)
    (aws_dir / "credentials").write_text(SAMPLE_CREDENTIALS)
    mgr = AWSFilesManager(aws_dir=aws_dir)

    managed = [{"profile": "alpha", "account_id": "111111111111", "role_name": "PowerUserAccess"}]
    report = mgr.inspect_aws_profiles(managed_profiles=managed, managed_session_name="keyfob")
    by_name = {p["name"]: p for p in report["profiles"]}
    assert by_name["legacy-alpha"]["duplicate_of"] == "alpha"
    assert by_name["dup-section"]["duplicate_section"] is True

    preview = mgr.cleanup_aws_files(
        remove_profiles={"legacy-alpha"},
        deduplicate=True,
        prune_orphaned_sso_sessions=True,
        dry_run=True,
    )
    assert preview["changed"] is True
    assert preview["dry_run"] is True
    assert preview["config_backup"] is None

    applied = mgr.cleanup_aws_files(
        remove_profiles={"legacy-alpha"},
        deduplicate=True,
        prune_orphaned_sso_sessions=True,
        dry_run=False,
    )
    assert applied["changed"] is True
    assert applied["pruned_sso_sessions"] == ["legacy"]
    assert applied["deduplicated_config"] == ["dup-section"]
    assert applied["deduplicated_credentials"] == ["dup-section"]
    assert mgr.purge_backups() >= 2


def test_remove_profile_cleans_aws_config_and_credentials(run_cli, tmp_config, fake_home):
    aws_mgr = AWSFilesManager(aws_dir=fake_home / ".aws")
    aws_mgr.update_config(
        "https://example.awsapps.com/start",
        "eu-west-1",
        AccountsConfig(tmp_config).get_profiles(only_enabled=False),
    )
    creds = aws_mgr.read_credentials()
    creds.add_section("beta")
    creds.set("beta", "aws_access_key_id", "ASIABETA")
    aws_mgr.write_credentials(creds)

    res = run_cli("remove-profile", "beta", config=tmp_config)
    assert res.returncode == ExitCode.SUCCESS, res.stderr
    assert "[profile beta]" not in aws_mgr.config_path.read_text()
    assert "[beta]" not in aws_mgr.credentials_path.read_text()
