"""One update per socket activation, outside the main service's process group."""

from __future__ import annotations

import hashlib
import json
import logging
import os
import secrets
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack, contextmanager
from pathlib import Path

if __name__ == '__main__':
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import httpx

from services.host_install import DEFAULT_ENV_FILE, install_root, read_version_metadata
from services.versions import installed_version, project_version
from services import server_update as updates
from services.server_update import LocalRequest, UpdateError, atomic_write
from services.update_download import fetch
from services.update_files import CONFIG_FILES, copy_database, healthy
from utils.process_lock import process_lock, scan_lock_path

logger = logging.getLogger('sena.updater')
SERVICE = 'sena-repo.service'
STAGES = {
    'check': '核实部署权限、版本和运行任务', 'download': '下载并核对目标提交',
    'prepare': '校验 Python 环境并准备新版本', 'backup': '创建并校验更新前备份',
    'restart': '正在重启服务端', 'verify': '等待服务恢复并验证版本', 'rollback': '正在恢复上一个版本',
}


def run(args: list[str], *, cwd: Path | None = None, timeout: int = 120, env=None) -> str:
    return subprocess.run(args, cwd=cwd, env=env, stdin=subprocess.DEVNULL, capture_output=True,
                          check=True, text=True, errors='replace', timeout=timeout).stdout.strip()


def prepare(root: Path, data: Path, source: Path) -> None:
    env = dict(os.environ, SENA_INSTALL_ROOT=str(root), SENA_DATA_PATH=str(data), SENA_STAGED_SOURCE=str(source))
    run(['/bin/bash', '-c', '''
source ./install.sh
ACTION=update
validate_paths
PYTHON_BIN="$(realpath "$VENV_DIR/bin/python")"
prepare_next_tree "$SENA_STAGED_SOURCE" || exit 1
STAGING=false
'''], cwd=root, timeout=900, env=env)


def _digest(path: Path) -> bytes:
    digest = hashlib.sha256()
    with path.open('rb') as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b''):
            digest.update(block)
    return digest.digest()


def _copy(source: Path, dest: Path) -> None:
    if source.is_symlink() or not source.is_file():
        raise UpdateError('备份来源包含无效文件')
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(source, dest)
    if _digest(source) != _digest(dest):
        raise UpdateError('备份校验失败')


def snapshot(root: Path, data: Path, folder: Path, env: Path, progress=None) -> None:
    files = [data / name for name in CONFIG_FILES if (data / name).exists()]
    for sub in ('covers', 'backgrounds', 'avatars'):
        directory = data / sub
        if directory.is_symlink():
            raise UpdateError('图片目录为符号链接，请由部署者手动备份和更新')
        if directory.is_dir():
            files.extend(f for f in directory.rglob('*') if not f.is_dir())
    required = sum(f.stat().st_size for f in files) + (data / 'sena_repo.db').stat().st_size
    if shutil.disk_usage(root).free < required + 1024**3:
        raise UpdateError('安装盘空间不足，备份后至少需要保留 1 GiB')
    folder.mkdir(mode=0o700, parents=True)
    for index, file in enumerate(files, 1):
        if not file.resolve().is_relative_to(data.resolve()):
            raise UpdateError('备份文件路径越界')
        _copy(file, folder / 'data' / file.relative_to(data))
        if progress:
            progress('正在备份图片和配置', {'done': index, 'total': len(files)})
    for name in ('.version', 'install.sh', 'uninstall.sh'):
        _copy(root / name, folder / name)
    if (root / 'server/config.yaml').exists():
        _copy(root / 'server/config.yaml', folder / 'config.yaml')
    _copy(env, folder / 'sena-repo.env')
    if progress:
        progress('正在备份并校验数据库', {})
    save_database(data, folder)


def save_database(data: Path, folder: Path) -> None:
    copy_database(data / 'sena_repo.db', folder / 'sena_repo.db')


def restore(folder: Path, root: Path, data: Path, env: Path) -> None:
    for name in ('.version', 'install.sh', 'uninstall.sh'):
        file = folder / name
        atomic_write(root / name, file.read_bytes(), file.stat().st_mode & 0o777)
    atomic_write(env, (folder / 'sena-repo.env').read_bytes())
    for name in CONFIG_FILES:
        before, current = folder / 'data' / name, data / name
        if current.is_symlink() or current.parent.is_symlink():
            raise UpdateError('配置文件路径异常，请手动恢复')
        if before.is_file():
            owner = current.stat() if current.exists() else data.stat()
            atomic_write(current, before.read_bytes(), before.stat().st_mode & 0o777)
            os.chown(current, owner.st_uid, owner.st_gid, follow_symlinks=False)
        elif current.is_file():
            current.unlink()
    db_path = data / 'sena_repo.db'
    if db_path.is_symlink():
        raise UpdateError('数据库路径异常，请手动恢复')
    copy_database(folder / 'sena_repo.db', db_path)


def control(action: str) -> None:
    run(['systemctl', action, SERVICE])


def wait_ready(version: str) -> None:
    port = int(os.environ.get('SENA_PORT', '11451'))
    deadline = time.monotonic() + 120
    with httpx.Client(trust_env=False, timeout=3) as client:
        while time.monotonic() < deadline:
            try:
                status = client.get(f'http://127.0.0.1:{port}/api/health').raise_for_status().json()
                if healthy(status, version):
                    control('is-active')
                    return
            except (httpx.HTTPError, ValueError, subprocess.SubprocessError):
                pass
            time.sleep(1)
    raise UpdateError('新版本启动失败或返回的版本不符')


def check_access(data: Path, request: LocalRequest) -> None:
    with updates.database(data) as db:
        if not updates.authorized(db, request.actor, request.session):
            raise UpdateError('更新授权或登录已失效')
        if updates.active_jobs(db):
            raise UpdateError(updates.BUSY)
    if updates.installed()[0] != request.current_sha:
        raise UpdateError('已安装版本发生变化，请重新检查')


def _ensure_data_lock(path: Path) -> None:
    # A first update must not leave a root-only scan lock in a non-root service's data directory.
    try:
        with path.open('xb') as handle:
            if os.geteuid() == 0:
                owner = path.parent.stat()
                os.fchown(handle.fileno(), owner.st_uid, owner.st_gid)
    except FileExistsError:
        pass


def switch(root: Path, data: Path, folder: Path, env: Path, target: dict, progress) -> tuple[str, str]:
    previous = installed_version(read_version_metadata())
    moved = []
    progress('restart')
    try:
        control('stop')
        # Close the gap between the live backup and shutdown, including session renewals.
        save_database(data, folder)
        for name in ('venv', 'server'):
            current, staged = root / name, root / f'{name}.next'
            if name == 'venv' and not staged.exists():
                continue
            current.rename(folder / name)
            moved.append(name)
            staged.rename(current)
        for name in ('install.sh', 'uninstall.sh'):
            atomic_write(root / name, (root / 'server' / name).read_bytes(), 0o755)
        lines = [line for line in env.read_text().splitlines() if not line.lstrip().startswith('SENA_VERSION=')]
        version = target['version']
        atomic_write(env, ('\n'.join([*lines, f'SENA_VERSION={version}', ''])).encode())
        progress('verify')
        control('start')
        wait_ready(version)
        ref = 'main' if target['channel'] == 'dev' else version
        baseline = project_version((root / 'server/VERSION').read_text())
        metadata = (f"SOURCE_SHA={target['sha']}\nSOURCE_VERSION={baseline}\nSOURCE_URL={updates.SOURCE}\n"
                    f"SOURCE_REF={ref}\nSOURCE_CHANNEL={target['channel']}\n")
        atomic_write(root / '.version', metadata.encode(), 0o644)
        return 'success', '更新完成，服务已通过健康检查'
    except Exception as exc:
        logger.error('Version switch failed: reason=%s', type(exc).__name__)
        try:
            try:
                progress('rollback')
            except OSError:
                logger.error('Could not persist rollback progress')
            control('stop')
            for name in reversed(moved):
                if (root / name).exists():
                    (root / name).rename(folder / f'{name}.failed')
                (folder / name).rename(root / name)
            if moved:
                restore(folder, root, data, env)
            control('start')
            wait_ready(previous)
            return 'rolled_back', '新版本未通过启动检查，已恢复原程序、数据库和配置'
        except Exception as recovery:
            logger.error('Update rollback failed: reason=%s', type(recovery).__name__)
            return 'recovery_required', '未能确认回滚成功，请部署者检查更新备份和服务日志'


@contextmanager
def maintenance(root: Path, data: Path, request: LocalRequest):
    with ExitStack() as stack:
        for path in (root / '.update-gate', data / '.restore.lock', scan_lock_path(data), data / '.agent-jobs.lock'):
            if path.parent == data:
                _ensure_data_lock(path)
            if path.is_symlink() or not stack.enter_context(process_lock(path)):
                raise UpdateError(updates.BUSY)
        check_access(data, request)
        yield


def execute(request: LocalRequest, data: Path, acknowledge, *, env: Path = DEFAULT_ENV_FILE) -> dict:
    root = install_root().resolve()
    task = dict(id=secrets.token_hex(8), channel=request.channel, version=request.target_version,
                status='running', started_at=int(time.time()))

    def record(stage, status='running', message=None, detail=None):
        now = int(time.time())
        changed = stage != task.get('stage') or status != task.get('status')
        if stage != task.get('stage'):
            if task.get('stage') == 'download':
                task['download'] = {**task['detail'], 'seconds': max(0, now - task['stage_started_at'])}
            task.update(stage_started_at=now, stage_index=list(STAGES).index(stage) + 1)
        if changed or message != task.get('message'):
            logger.info('Server update: task=%s stage=%s status=%s message=%s',
                        task['id'], stage, status, message or STAGES[stage])
        elif now == task.get('updated_at') and detail and detail.get('done') != detail.get('total'):
            return
        task.update(stage=stage, status=status, message=message or STAGES[stage], updated_at=now,
                    detail=detail if detail is not None else (task.get('detail', {}) if status == 'failed' else {}))
        atomic_write(root / '.update-state.json', json.dumps(task).encode(), 0o644)

    def download_progress(detail):
        source = '官方源' if detail['source'] == 'official' else '镜像源'
        action = {'manifest': '获取目标提交和文件清单', 'objects': '下载服务端文件', 'verify': '核对服务端文件'}
        reconnect = '重新连接，' if detail.get('reconnect') and detail['action'] == 'manifest' else ''
        record('download', message=f"{source} · {reconnect}{action[detail['action']]}", detail=detail)

    lock = root / '.install.lock'
    if lock.is_symlink():
        raise UpdateError('安装锁路径异常')
    with process_lock(lock) as idle:
        if not idle:
            raise UpdateError(updates.BUSY)
        with maintenance(root, data, request):
            record('check')
        logger.info('Server update requested: task=%s actor_ref=%s from=%s to=%s', task['id'],
                    updates.read_record(updates.ACCESS_FILE)[str(request.actor)][:12],
                    request.current_sha[:7], request.target_sha[:7])
        try:
            acknowledge(dict(task))
            target = updates.resolve_release(request.channel, request.current_sha)
            updates.validate_target(request, target)
            if request.current_sha == target['sha']:
                from cli.operations import _persist_update_channel
                with maintenance(root, data, request):
                    _persist_update_channel(request.channel, expected_sha=request.current_sha)
                record('check', 'success', '更新通道已保存，当前提交无需重装')
                return task
            if shutil.disk_usage(root).free < 1024**3:
                raise UpdateError('安装盘可用空间不足 1 GiB，请清理空间后重试')
            with tempfile.TemporaryDirectory(dir=root) as tmp:
                source = fetch(Path(tmp), target['sha'], download_progress)
                record('prepare')
                prepare(root, data, source)
            # Revalidate after the network wait. No backup or write outage on a failed download.
            with maintenance(root, data, request):
                record('backup')
                backup_root = root / 'update-backups'
                if backup_root.is_symlink():
                    raise UpdateError('备份目录不能使用符号链接')
                backup_root.mkdir(mode=0o700, exist_ok=True)
                folder = backup_root / task['id']
                snapshot(root, data, folder, env, lambda msg, detail: record('backup', message=msg, detail=detail))
                task['backup'] = True
                if (folder / 'config.yaml').is_file():
                    shutil.copy2(folder / 'config.yaml', root / 'server.next/config.yaml')
                check_access(data, request)
                status, message = switch(root, data, folder, env, target, record)
                record(task['stage'], status, message)
        except Exception as exc:
            logger.error('Server update failed: task=%s reason=%s', task['id'], type(exc).__name__)
            message = str(exc) if isinstance(exc, UpdateError) else f"{STAGES[task['stage']]}失败，请查看更新服务日志"
            record(task['stage'], 'failed', message)
        return task


def serve(listener: socket.socket, data: Path) -> None:
    with listener.accept()[0] as conn:
        conn.settimeout(8)
        try:
            with conn.makefile('rb') as stream:
                line = stream.readline(2048)
            if line == updates.INITIALIZE:
                from cli.update_access import finish_initial_access
                result = finish_initial_access(data)
                conn.sendall(json.dumps({'enrollment': result}).encode() + b'\n')
                return
            request = LocalRequest.model_validate_json(line)
            execute(request, data, lambda task: conn.sendall(json.dumps({'task': task}).encode() + b'\n'))
        except (UpdateError, ValueError, OSError) as exc:
            message = str(exc) if isinstance(exc, UpdateError) else '本机更新请求未通过校验'
            logger.warning('Update request rejected: %s', type(exc).__name__)
            conn.sendall(json.dumps({'error': message}).encode() + b'\n')


if __name__ == '__main__':
    if (os.geteuid() != 0 or os.environ.get('LISTEN_PID') != str(os.getpid())
            or os.environ.get('LISTEN_FDS') != '1' or not os.environ.get('SENA_DATA_PATH')):
        raise SystemExit('Only the installed systemd socket may activate the updater')
    logging.basicConfig(level=logging.INFO)
    logging.getLogger('httpx').setLevel(logging.WARNING)
    os.environ['SENA_INSTALL_ROOT'] = str(Path(__file__).resolve().parent.parent)
    with socket.socket(fileno=3) as listener:
        serve(listener, Path(os.environ['SENA_DATA_PATH']).resolve())
