"""Locking and file permission invariants."""

import os
import subprocess
import sys
import textwrap
from pathlib import Path

import pytest

from keyfob import paths
from keyfob.awsfiles import AWSFilesManager, file_lock
from keyfob.config import AccountsConfig
from keyfob.errors import ExitCode, KeyfobError

REPO = Path(__file__).resolve().parents[1]


@pytest.fixture
def mgr(tmp_path):
    return AWSFilesManager(aws_dir=tmp_path / "aws")


def test_lock_is_held_for_the_duration_of_the_block(mgr):
    with file_lock(mgr.lock_path):
        with pytest.raises(KeyfobError) as excinfo:
            with file_lock(mgr.lock_path):
                pass
    assert excinfo.value.code == ExitCode.LOCK_HELD


def test_lock_is_released_after_the_block(mgr):
    with file_lock(mgr.lock_path):
        pass
    with file_lock(mgr.lock_path):
        pass


def test_lock_is_released_when_body_raises(mgr):
    with pytest.raises(RuntimeError):
        with file_lock(mgr.lock_path):
            raise RuntimeError("boom")
    with file_lock(mgr.lock_path):
        pass


def test_a_second_renew_exits_lock_held(run_cli, fake_home):
    lock_path = fake_home / ".aws" / ".keyfob.lock"
    holder = subprocess.Popen(
        [
            sys.executable,
            "-c",
            textwrap.dedent(f"""
                import sys, time
                sys.path.insert(0, {str(REPO)!r})
                from pathlib import Path
                from keyfob.awsfiles import file_lock
                with file_lock(Path({str(lock_path)!r})):
                    print("locked", flush=True)
                    time.sleep(30)
            """),
        ],
        stdout=subprocess.PIPE,
        text=True,
        env=os.environ.copy(),
    )
    try:
        assert holder.stdout is not None
        assert holder.stdout.readline().strip() == "locked"
        result = run_cli("renew")
        assert result.returncode == ExitCode.LOCK_HELD, result.stderr
    finally:
        holder.kill()
        holder.wait()


def test_credentials_and_backups_are_never_world_readable(mgr):
    creds = mgr.read_credentials()
    creds.add_section("alpha")
    creds.set("alpha", "aws_secret_access_key", "secret")
    mgr.write_credentials(creds)
    mgr.write_credentials(creds)

    assert (mgr.credentials_path.stat().st_mode & 0o077) == 0

    backups = list(paths.backup_dir().glob("credentials.*.bak"))
    assert backups
    for backup in backups:
        assert (backup.stat().st_mode & 0o077) == 0
    assert (paths.backup_dir().stat().st_mode & 0o077) == 0


def test_backups_do_not_land_next_to_live_credentials_file(mgr):
    creds = mgr.read_credentials()
    creds.add_section("alpha")
    creds.set("alpha", "aws_access_key_id", "AKIAEXAMPLE")
    mgr.write_credentials(creds)
    mgr.write_credentials(creds)

    assert not mgr.credentials_path.with_suffix(".bak").exists()


def test_backup_history_is_bounded(mgr):
    creds = mgr.read_credentials()
    creds.add_section("alpha")
    creds.set("alpha", "aws_access_key_id", "AKIAEXAMPLE")
    mgr.write_credentials(creds)

    for index in range(6):
        mgr.backup_credentials(keep=3)
        for existing in sorted(paths.backup_dir().glob("credentials.*.bak"))[:1]:
            existing.rename(existing.with_name(f"credentials.2020010{index}T000000Z.bak"))

    assert len(list(paths.backup_dir().glob("credentials.*.bak"))) <= 4


def test_purge_backups_removes_every_copy(mgr):
    creds = mgr.read_credentials()
    creds.add_section("alpha")
    creds.set("alpha", "aws_secret_access_key", "secret")
    mgr.write_credentials(creds)
    mgr.write_credentials(creds)

    mgr.purge_backups()
    assert not list(paths.backup_dir().glob("credentials.*.bak"))


def test_saving_accounts_yaml_preserves_parent_permissions(tmp_path):
    cfg_dir = tmp_path / "cfg"
    cfg_dir.mkdir(mode=0o755)
    config_path = cfg_dir / "accounts.yaml"
    config_path.write_text(
        "sso_start_url: https://example.awsapps.com/start\n"
        "sso_region: eu-west-1\n"
        "profiles: []\n"
    )
    os.chmod(config_path, 0o644)

    config = AccountsConfig(config_path)
    config.save()

    assert (cfg_dir.stat().st_mode & 0o777) == 0o755
    assert (config_path.stat().st_mode & 0o777) == 0o644
