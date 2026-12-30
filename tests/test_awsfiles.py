"""~/.aws/config and ~/.aws/credentials handling."""

import textwrap

import pytest

from keyfob.awsfiles import AWSFilesManager, atomic_write

PROFILES = [
    {"profile": "dev", "account_id": "111111111111", "role_name": "PowerUserAccess"},
]
START_URL = "https://example.awsapps.com/start"


@pytest.fixture
def mgr(tmp_path):
    return AWSFilesManager(aws_dir=tmp_path / "aws")


def sections(text: str) -> list[str]:
    return [line.strip() for line in text.splitlines() if line.strip().startswith("[")]


def test_writes_a_managed_block_on_a_fresh_machine(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()
    assert "# >>> keyfob managed >>>" in written
    assert sections(written).count("[profile dev]") == 1


def test_adopts_a_pre_existing_section_instead_of_duplicating_it(mgr):
    mgr.config_path.parent.mkdir(parents=True, exist_ok=True)
    mgr.config_path.write_text(textwrap.dedent("""\
        [profile dev]
        sso_start_url = https://example.awsapps.com/start
        sso_region = eu-west-1
        sso_account_id = 111111111111
        sso_role_name = PowerUserAccess
        cli_pager =

        [profile unrelated]
        region = us-east-1
        """))

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert sections(written).count("[profile dev]") == 1
    assert "[profile unrelated]" in written


def test_adoption_preserves_unmanaged_keys(mgr):
    mgr.config_path.parent.mkdir(parents=True, exist_ok=True)
    mgr.config_path.write_text(textwrap.dedent("""\
        [profile dev]
        sso_account_id = 111111111111
        cli_pager =
        output = json
        """))

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert "output = json" in written
    assert "cli_pager" in written


def test_managed_account_id_wins_over_adopted(mgr):
    mgr.config_path.parent.mkdir(parents=True, exist_ok=True)
    mgr.config_path.write_text("[profile dev]\nsso_account_id = 999999999999\n")

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert "sso_account_id = 111111111111" in written
    assert "999999999999" not in written


def test_profiles_point_at_refreshable_sso_session(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert "[sso-session keyfob]" in written
    assert "sso_registration_scopes = sso:account:access" in written
    assert "sso_session = keyfob" in written


def test_managed_profile_never_carries_both_sso_session_and_start_url(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    block = mgr.config_path.read_text().split("[profile dev]", 1)[1]

    assert "sso_session" in block
    assert "sso_start_url" not in block


def test_migrating_legacy_profile_drops_inline_start_url(mgr):
    mgr.config_path.parent.mkdir(parents=True, exist_ok=True)
    mgr.config_path.write_text(textwrap.dedent("""\
        [profile dev]
        sso_start_url = https://example.awsapps.com/start
        sso_region = eu-west-1
        sso_account_id = 111111111111
        sso_role_name = PowerUserAccess
        output = json
        """))

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()
    profile_block = written.split("[profile dev]", 1)[1]

    assert "sso_start_url" not in profile_block
    assert "sso_session = keyfob" in profile_block
    assert "output = json" in written


def test_stray_sso_session_block_is_not_duplicated(mgr):
    mgr.config_path.parent.mkdir(parents=True, exist_ok=True)
    mgr.config_path.write_text(textwrap.dedent("""\
        [sso-session keyfob]
        sso_start_url = https://stale.awsapps.com/start
        sso_region = us-east-1

        [profile unrelated]
        region = us-east-1
        """))

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert sections(written).count("[sso-session keyfob]") == 1
    assert "https://stale.awsapps.com/start" not in written
    assert "[profile unrelated]" in written


def test_differently_named_sso_session_is_left_alone(mgr):
    mgr.config_path.parent.mkdir(parents=True, exist_ok=True)
    mgr.config_path.write_text(textwrap.dedent("""\
        [sso-session other-session]
        sso_start_url = https://other.awsapps.com/start
        sso_region = us-east-1
        """))

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert "[sso-session other-session]" in written
    assert "[sso-session keyfob]" in written


def test_session_name_is_configurable(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES, session_name="custom")
    written = mgr.config_path.read_text()

    assert "[sso-session custom]" in written
    assert "sso_session = custom" in written


def test_update_is_idempotent(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    once = mgr.config_path.read_text()
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    twice = mgr.config_path.read_text()
    assert once == twice


def test_block_is_rewritten_in_place(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    mgr.config_path.write_text(
        mgr.config_path.read_text() + "\n[profile written-after]\nregion = us-east-1\n"
    )

    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    written = mgr.config_path.read_text()

    assert written.index("[profile dev]") < written.index("[profile written-after]")


def test_config_and_parent_permissions(mgr):
    mgr.update_config(START_URL, "eu-west-1", PROFILES)
    assert (mgr.config_path.stat().st_mode & 0o777) == 0o600
    assert (mgr.aws_dir.stat().st_mode & 0o777) == 0o700


def test_atomic_write_leaves_original_intact_on_error(tmp_path):
    target = tmp_path / "creds"
    target.write_text("original")

    def _explode(f):
        f.write("partial")
        raise RuntimeError("boom")

    with pytest.raises(RuntimeError):
        atomic_write(target, _explode)

    assert target.read_text() == "original"
    assert not list(tmp_path.glob(".creds.*.tmp"))


def test_credentials_round_trip_preserves_percent_sign(mgr):
    creds = mgr.read_credentials()
    creds.add_section("dev")
    creds.set("dev", "aws_secret_access_key", "abc%def%%ghi")
    mgr.write_credentials(creds)

    assert mgr.read_credentials().get("dev", "aws_secret_access_key") == "abc%def%%ghi"


def test_credentials_file_is_not_world_readable(mgr):
    creds = mgr.read_credentials()
    creds.add_section("dev")
    creds.set("dev", "aws_access_key_id", "AKIAEXAMPLE")
    mgr.write_credentials(creds)

    assert (mgr.credentials_path.stat().st_mode & 0o077) == 0


def test_sync_default_credentials_mirrors_and_preserves_unmanaged(mgr):
    creds = mgr.read_credentials()
    creds.add_section("default")
    creds.set("default", "aws_access_key_id", "AKIAUNMANAGED")

    # Clearing when [default] is NOT managed by keyfob leaves it untouched.
    assert mgr.sync_default_credentials(creds, None) is False
    assert creds.get("default", "aws_access_key_id") == "AKIAUNMANAGED"

    # Mirroring from a profile with no creds yet is a safe no-op.
    assert mgr.sync_default_credentials(creds, "missing") is False

    creds.add_section("dev")
    creds.set("dev", "aws_access_key_id", "ASIADEV")
    creds.set("dev", "aws_secret_access_key", "secret")
    creds.set("dev", "aws_session_token", "token")
    creds.set("dev", "x_credentials_expiration", "2026-12-30T20:00:00Z")

    assert mgr.sync_default_credentials(creds, "dev") is True
    assert creds.get("default", "aws_access_key_id") == "ASIADEV"
    assert creds.get("default", "aws_session_token") == "token"
    assert creds.get("default", "x_keyfob_default_source") == "dev"

    # Clearing a keyfob-managed [default] removes the section cleanly.
    assert mgr.sync_default_credentials(creds, None) is True
    assert not creds.has_section("default")
