"""accounts.yaml loading, validation, and round-tripping."""

import textwrap

import pytest

from keyfob.config import AccountsConfig, expand_yaml_env, write_new_config
from keyfob.errors import ExitCode

VALID = """\
# personal profiles
sso_start_url: https://example.awsapps.com/start
sso_region: eu-west-1
profiles:
  - profile: alpha
    account_id: "111111111111"   # dev
    role_name: PowerUserAccess
    enabled: true
"""


def write(tmp_path, text, name="accounts.yaml"):
    path = tmp_path / name
    path.write_text(textwrap.dedent(text))
    return path


def test_loads_a_valid_config(tmp_path):
    config = AccountsConfig(write(tmp_path, VALID))
    assert config.sso_start_url == "https://example.awsapps.com/start"
    assert config.sso_region == "eu-west-1"
    assert len(config.get_profiles()) == 1


def test_missing_file_is_a_filesystem_error(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(tmp_path / "nope.yaml")
    assert excinfo.value.code == ExitCode.FILESYSTEM_ERROR


def test_empty_file_is_reported_not_crashed(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, ""))
    assert excinfo.value.code == ExitCode.USAGE_ERROR
    assert "empty" in str(excinfo.value)


def test_malformed_yaml_is_reported(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, "sso_start_url: [unclosed\n"))
    assert excinfo.value.code == ExitCode.USAGE_ERROR


def test_top_level_must_be_a_mapping(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, "- a\n- b\n"))
    assert excinfo.value.code == ExitCode.USAGE_ERROR


def test_every_problem_is_reported_at_once(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, """\
            sso_start_url: ""
            profiles:
              - profile: alpha
                account_id: 123
        """))
    message = str(excinfo.value)
    assert "sso_start_url" in message
    assert "sso_region" in message
    assert "account_id" in message
    assert "role_name" in message


def test_unquoted_account_id_is_rejected(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, """\
            sso_start_url: https://example.awsapps.com/start
            sso_region: eu-west-1
            profiles:
              - profile: alpha
                account_id: 111111111111
                role_name: Role
        """))
    assert 'account_id: "111111111111"' in str(excinfo.value)


def test_short_account_id_is_rejected(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, """\
            sso_start_url: https://example.awsapps.com/start
            sso_region: eu-west-1
            profiles:
              - profile: alpha
                account_id: "1234"
                role_name: Role
        """))
    assert "12 digits" in str(excinfo.value)


def test_duplicate_profile_names_are_rejected(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, """\
            sso_start_url: https://example.awsapps.com/start
            sso_region: eu-west-1
            profiles:
              - profile: alpha
                account_id: "111111111111"
                role_name: Role
              - profile: alpha
                account_id: "222222222222"
                role_name: Role
        """))
    assert "duplicate" in str(excinfo.value)


def test_only_enabled_filters(tmp_path):
    config = AccountsConfig(write(tmp_path, """\
        sso_start_url: https://example.awsapps.com/start
        sso_region: eu-west-1
        profiles:
          - profile: alpha
            account_id: "111111111111"
            role_name: Role
            enabled: true
          - profile: beta
            account_id: "222222222222"
            role_name: Role
            enabled: false
    """))
    assert [p["profile"] for p in config.get_profiles(only_enabled=True)] == ["alpha"]
    assert len(config.get_profiles()) == 2


def test_save_preserves_comments_and_quoting(tmp_path):
    path = write(tmp_path, VALID)
    config = AccountsConfig(path)
    config.raw_data["profiles"][0]["enabled"] = False
    config.save()

    saved = path.read_text()
    assert "# personal profiles" in saved
    assert "# dev" in saved
    assert "enabled: false" in saved
    assert isinstance(AccountsConfig(path).get_profiles()[0]["account_id"], str)


def test_save_does_not_expand_env_placeholders_on_disk(tmp_path, monkeypatch):
    monkeypatch.setenv("TEST_ROLE_VAR", "ExpandedRole")
    path = write(tmp_path, """\
        sso_start_url: https://example.awsapps.com/start
        sso_region: eu-west-1
        profiles:
          - profile: alpha
            account_id: "111111111111"
            role_name: ${TEST_ROLE_VAR}
    """)
    config = AccountsConfig(path)
    assert config.get_profiles()[0]["role_name"] == "ExpandedRole"
    config.save()
    assert "${TEST_ROLE_VAR}" in path.read_text()


def test_env_expansion_handles_nested_structures():
    import os

    os.environ["TEST_NESTED_VAR"] = "value"
    try:
        result = expand_yaml_env({"a": ["$TEST_NESTED_VAR", {"b": "$TEST_NESTED_VAR"}], "c": 1})
        assert result == {"a": ["value", {"b": "value"}], "c": 1}
    finally:
        del os.environ["TEST_NESTED_VAR"]


def test_write_new_config_creates_valid_quoted_yaml(tmp_path):
    target = tmp_path / "nested" / "accounts.yaml"
    write_new_config(
        path=target,
        sso_start_url="https://example.awsapps.com/start",
        sso_region="eu-west-1",
        profiles=[
            {
                "profile": "dev",
                "account_id": "111111111111",
                "role_name": "PowerUserAccess",
                "enabled": True,
            }
        ],
        session_name="keyfob",
        ca_bundle="/tmp/corp.pem",
        default_profile="dev",
    )
    loaded = AccountsConfig(target)
    assert loaded.sso_start_url == "https://example.awsapps.com/start"
    assert loaded.ca_bundle == "/tmp/corp.pem"
    assert loaded.default_profile == "dev"
    assert isinstance(loaded.get_profiles()[0]["account_id"], str)
    assert '"111111111111"' in target.read_text()


def test_unknown_default_profile_is_rejected(tmp_path):
    with pytest.raises(Exception) as excinfo:
        AccountsConfig(write(tmp_path, """\
            sso_start_url: https://example.awsapps.com/start
            sso_region: eu-west-1
            default_profile: nonexistent
            profiles:
              - profile: alpha
                account_id: "111111111111"
                role_name: Role
        """))
    assert "default_profile" in str(excinfo.value)
