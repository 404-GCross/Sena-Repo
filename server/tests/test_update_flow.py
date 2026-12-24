import os
import sys
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from cli import common, operations


class UpdateSourceTests(unittest.TestCase):
    def test_channel_and_annotated_commit_resolved_in_one_git_query(self):
        with tempfile.TemporaryDirectory() as tmp:
            def git(*args):
                return subprocess.check_output(["git", "-C", tmp, *args], text=True).strip()

            git("init", "-q", "-b", "main")
            git("-c", "user.name=Test", "-c", "user.email=t@example.invalid",
                "commit", "-qm", "fixture", "--allow-empty")
            sha = git("rev-parse", "HEAD")
            git("tag", "v1.2.0")
            git("tag", "v1.3.0-beta.2")
            latest = "v1.3.0-beta.10"
            git("-c", "user.name=Test", "-c", "user.email=t@example.invalid", "tag", "-am", "beta", latest)
            for channel, expected in (("beta", latest), ("release", "v1.2.0"), ("dev", "main")):
                with self.subTest(channel=channel), patch.object(
                    common.subprocess, "run", wraps=subprocess.run
                ) as run:
                    self.assertEqual(operations.resolve_remote_source(tmp, channel, "main"), (expected, sha, tmp))
                    self.assertEqual(run.call_count, 1)

    def test_unreachable_primary_uses_mirror_before_retrying_with_http(self):
        sha = "b" * 40
        with patch.object(operations, "mirror_candidates", return_value=["mirror"]), patch.object(
            operations, "remote_refs_via_git", side_effect=[None, {"refs/heads/main": sha}]
        ), patch.object(operations, "remote_refs_via_http") as http:
            self.assertEqual(operations.resolve_remote_source("primary", "dev", "main"), ("main", sha, "mirror"))
            http.assert_not_called()


class InstallerUpdateTests(unittest.TestCase):
    script = Path(__file__).resolve().parents[1] / "install.sh"

    def run_shell(self, body, **env):
        env.setdefault('HELPER', str(self.script.parent / 'services' / 'update_files.py'))
        # Exercise the shipped functions without running the host installer entry point.
        functions = self.script.read_text().split('\ncase "$ACTION" in\n')[0]
        with tempfile.TemporaryDirectory() as tmp:
            prefix = '''
INSTALL_ROOT="$PWD/install"
DATA_PATH="$PWD/data"
validate_paths
ENV_FILE="$PWD/config.env"
SERVICE_FILE="$PWD/service"
CLI_BIN="$PWD/senacli"
ENV_DIR="$PWD"
GAMES_PATH="$PWD/games"
PATCH_DIR="$PWD/patch"
ACTION=update
'''
            return subprocess.run(["bash", "-c", functions + prefix + body], cwd=tmp,
                                  env={**os.environ, **env}, text=True, capture_output=True)

    def test_health_uses_saved_port_without_executing_environment_file(self):
        result = self.run_shell('''
printf '%s\n' 'OTHER=$(touch sourced)' 'SENA_PORT=11111' 'SENA_PORT="23456"' > "$ENV_FILE"
load_service_port
curl() { [[ "${!#}" == http://127.0.0.1:23456/api/health ]]; }
[[ "$PORT_VALUE" == 23456 && ! -e sourced ]]
wait_for_health
''')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_installer_passes_deployment_and_noninteractive_policy_under_existing_lock(self):
        result = self.run_shell('''
mkdir -p "$VENV_DIR/bin" "$APP_DIR/cli"
ln -s "$SENA_PYTHON_BIN" "$VENV_DIR/bin/python"
touch "$APP_DIR/cli/__init__.py"
cat > "$APP_DIR/cli/update_access.py" <<'PY'
import os
from pathlib import Path
def install_access(data, *, interactive, locked):
    assert data == Path(os.environ['SENA_DATA_PATH'])
    assert locked and not interactive
    (Path(os.environ['SENA_INSTALL_ROOT']) / 'signal').touch()
PY
lock_install_root
configure_update_access
test -f "$INSTALL_ROOT/signal"
''', SENA_PYTHON_BIN=sys.executable, SENA_UPDATE_NONINTERACTIVE='1')
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_moved_ref_rejected_before_python_setup_or_service_switch(self):
        result = self.run_shell('''
REPO_CACHE_DIR="$PWD/cache"
mkdir -p "$REPO_CACHE_DIR/.git" "$REPO_CACHE_DIR/server"
touch "$REPO_CACHE_DIR/server/requirements.txt"
git_https_helper_ok() { return 0; }
ensure_repo_url() { exit 55; }
run_git_source_fetch() { return 0; }
git() { if [[ "$*" == *rev-parse* ]]; then echo changed; fi; }
remote_server_dir
''', SENA_EXPECTED_SHA="a" * 40)
        self.assertEqual(result.returncode, 1)
        self.assertIn("ref changed after confirmation", result.stderr)

    def test_archive_fallback_uses_confirmed_commit_not_moving_branch(self):
        result = self.run_shell('''
mkdir source
git -C source init -q
touch source/content
git -C source add content
git -C source -c user.name=Test -c user.email=t@example.invalid commit -qm fixture
EXPECTED_SHA=$(git -C source rev-parse HEAD)
git -C source archive --format=tar.gz --prefix=repo/ HEAD > fixture.tar.gz
curl() { [[ " $* " == *"/archive/$EXPECTED_SHA.tar.gz "* ]] && cp fixture.tar.gz "${!#}"; }
remote_ref_sha_via_http() { exit 55; }
fetch_source_via_archive main
[[ $(cat "$REPO_CACHE_DIR/.sena-source-sha") == "$EXPECTED_SHA" ]]
EXPECTED_SHA=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
if fetch_source_via_archive main; then exit 10; fi
[[ $(cat "$REPO_CACHE_DIR/.sena-source-sha") != "$EXPECTED_SHA" ]]
''', SENA_PYTHON_BIN=sys.executable)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_inflight_write_prevents_cutover(self):
        result = self.run_shell('''
mkdir -p "$APP_DIR/services"
cp "$HELPER" "$APP_DIR/services/update_files.py"
exec 6>>"$INSTALL_ROOT/.update-gate"
flock -s 6
stop_service_if_exists() { echo STOPPED; }
prepare_switch
''')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('a write is still active', result.stderr)
        self.assertNotIn('STOPPED', result.stdout)

    def test_health_waits_for_expected_release(self):
        result = self.run_shell('''
ROLLBACK_DIR=$(mktemp -d "$PWD/recovery-XXXXXXXX")
cp "$HELPER" "$ROLLBACK_DIR/update_files.py"
systemctl() { return 0; }
sleep() { SECONDS=9999; }
curl() { echo '{"status":"ok","version":"old"}'; }
if wait_for_health new; then exit 7; fi
wait_for_health old
''', SENA_PYTHON_BIN=sys.executable)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_fresh_install_of_an_older_tag_can_verify_health(self):
        result = self.run_shell('''
mkdir -p "$NEXT_SERVER"
stop_service_if_exists() { :; }
prepare_switch
check_health_response old <<<'{"status":"ok","version":"old"}'
if check_health_response new <<<'{"status":"ok","version":"old"}'; then exit 9; fi
''', SENA_PYTHON_BIN=sys.executable)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_switch_errors_restore_the_old_installation(self):
        for fail in ('before_move', 'half_move', 'write_environment_file', 'install_control_scripts',
                     'install_cli_command', 'write_systemd_service', 'start_service', 'wait_for_health',
                     'write_version_metadata'):
            with self.subTest(fail=fail):
                result = self.run_shell('''
mkdir -p "$APP_DIR/services" "$VENV_DIR" "$DATA_PATH"
cp "$HELPER" "$APP_DIR/services/update_files.py"
echo old > "$APP_DIR/revision"
echo old > "$VENV_DIR/revision"
echo old > "$CONTROL_INSTALLER"
echo old > "$CLI_BIN"
echo old > "$SERVICE_FILE"
echo old > "$VERSION_FILE"
echo SENA_VERSION=old > "$ENV_FILE"
echo old > "$DATA_PATH/config.yaml"
"$PYTHON_BIN" -c 'import sqlite3; sqlite3.connect("data/sena_repo.db").execute("create table original(x)")'
require_root() { :; }; require_systemd() { :; }; validate_paths() { :; }
detect_arch() { :; }; install_system_dependencies() { :; }; resolve_source_server_dir() { echo source; }
installed_version_value() { echo new; }; systemctl() { :; }; service_log_tail() { :; }
prepare_next_tree() { mkdir -p "$NEXT_SERVER" "$NEXT_VENV"; echo new > "$NEXT_SERVER/revision"; }
stop_service_if_exists() { :; }
if [[ $FAIL == before_move ]]; then activate_next_tree() { return 72; }; fi
if [[ $FAIL == half_move ]]; then activate_next_tree() { mv "$APP_DIR" "$PREV_SERVER"; return 72; }; fi
step() { [[ "$1" != "$FAIL" ]]; }
install_control_scripts() { echo new > "$CONTROL_INSTALLER"; step install_control_scripts; }
install_cli_command() { echo new > "$CLI_BIN"; step install_cli_command; }
write_systemd_service() { echo new > "$SERVICE_FILE"; step write_systemd_service; }
write_environment_file() { echo SENA_VERSION=new > "$ENV_FILE"; step write_environment_file; }
start_service() {
  if [[ $(cat "$APP_DIR/revision") == old ]]; then return 0; fi
  echo new > "$DATA_PATH/config.yaml"
  "$PYTHON_BIN" -c 'import sqlite3; sqlite3.connect("data/sena_repo.db").execute("drop table original")'
  step start_service
}
wait_for_health() {
  if [[ "$1" == new ]]; then step wait_for_health; return; fi
  [[ "$1" == old && $(cat "$ENV_FILE") == SENA_VERSION=old ]] || return 1
  for path in "$APP_DIR/revision" "$VENV_DIR/revision" "$CONTROL_INSTALLER" "$SERVICE_FILE" "$CLI_BIN" "$VERSION_FILE" "$DATA_PATH/config.yaml"; do
    [[ $(cat "$path") == old ]] || return 1
  done
  "$PYTHON_BIN" -c 'import sqlite3; sqlite3.connect("data/sena_repo.db").execute("select * from original")' || return 1
  echo VERIFIED
}
write_version_metadata() { echo new > "$VERSION_FILE"; step write_version_metadata; }
install_or_update
''', SENA_PYTHON_BIN=sys.executable, FAIL=fail)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn('VERIFIED', result.stdout, result.stderr)

    def test_code_only_switch_and_rollback_keep_venv(self):
        result = self.run_shell('''
mkdir -p "$APP_DIR" "$VENV_DIR/bin" "$PWD/source"
printf 'before' > "$APP_DIR/revision"
printf 'after' > source/revision
touch "$APP_DIR/requirements.txt" source/requirements.txt
PYTHON_BIN="$PWD/runtime"
cat > "$PYTHON_BIN" <<'SH'
#!/bin/sh
case "$*" in
  *platform.python_version*) echo 3.12.1 ;;
  *'pip --isolated check'*) test ! -e broken ;;
  *'--dry-run --no-index'*|*'import fastapi'*) exit 0 ;;
  *) exit 99 ;;
esac
SH
chmod +x "$PYTHON_BIN"
ln -s "$PYTHON_BIN" "$VENV_DIR/bin/python"
echo 'version = 3.12.1' > "$VENV_DIR/pyvenv.cfg"
inode=$(stat -c %i "$VENV_DIR")
prepare_next_tree "$PWD/source"
[[ "$REUSE_VENV" == true && ! -e "$NEXT_VENV" ]]
touch broken
if can_reuse_venv; then exit 10; fi
rm broken
if SENA_REBUILD_VENV=1 can_reuse_venv; then exit 11; fi
echo dependency >> "$NEXT_SERVER/requirements.txt"
if can_reuse_venv; then exit 12; fi
ROLLBACK_DIR="$PWD/install"
activate_next_tree
[[ $(cat "$APP_DIR/revision") == after && ! -e "$PREV_VENV" ]]
systemctl() { :; }; write_systemd_service() { :; }; install_cli_command() { :; }
install_control_scripts() { :; }; start_service() { :; }
wait_for_health() { [[ -x "$VENV_DIR/bin/python" && $(cat "$APP_DIR/revision") == before ]]; }
rollback_update
[[ "$inode" == "$(stat -c %i "$VENV_DIR")" ]]
''')
        self.assertEqual(result.returncode, 0, result.stderr)
