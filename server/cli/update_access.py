"""Host-only enrollment of the socket-activated server updater."""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import subprocess
from contextlib import nullcontext
from pathlib import Path

from cli.common import audit, echo, fail
from services.host_install import DEFAULT_ENV_FILE, in_docker, install_root, read_version_metadata
from services.versions import source_version
from config import load_config
from services.server_update import (ACCESS_FILE, PENDING_FIRST, SOCKET, UpdateError, atomic_write,
                                    database, identity, installed, read_record)
from utils.process_lock import process_lock

logger = logging.getLogger(__name__)
PENDING_CHOICE = {'_pending': 'choice'}


def units(root: Path, user: str) -> dict[str, str]:
    if not re.fullmatch(r'/[a-zA-Z0-9._/@+-]+', str(root)) or not re.fullmatch(r'[a-zA-Z0-9_.-]+', user):
        raise UpdateError('不支持的服务路径或运行用户')
    return {
        'sena-repo-updater.socket': f'''[Unit]
Description=Sena Repo local update socket

[Socket]
ListenStream={SOCKET}
SocketUser={user}
SocketMode=0600
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
''',
        'sena-repo-updater.service': f'''[Unit]
Description=Sena Repo independent server updater

[Service]
Type=exec
WorkingDirectory={root}
EnvironmentFile={DEFAULT_ENV_FILE}
ExecStart={root}/venv/bin/python -I -B {root}/server/updater.py
PrivateTmp=yes
NoNewPrivileges=yes
UMask=0022
''',
    }


def provision(root: Path) -> None:
    installed()
    if not Path('/run/systemd/system').is_dir() or not DEFAULT_ENV_FILE.is_file():
        raise UpdateError('请先通过标准安装脚本部署 systemd 服务')
    for path in (root, root / 'server', root / 'server/updater.py', root / 'install.sh', root / 'venv'):
        if path.is_symlink() or path.stat().st_uid != 0 or path.stat().st_mode & 0o022:
            raise UpdateError('更新程序及安装目录必须由 root 管理，且不能允许组或其他用户写入')

    def ctl(*args):
        return subprocess.run(['systemctl', *args], check=True, timeout=20,
                              capture_output=True, text=True).stdout.strip()

    if ctl('show', '-p', 'WorkingDirectory', '--value', 'sena-repo.service') != str(root / 'server'):
        raise UpdateError('系统服务与本机安装目录不一致')
    user = ctl('show', '-p', 'User', '--value', 'sena-repo.service') or 'root'
    gate = root / '.update-gate'
    if not gate.exists():
        atomic_write(gate, b'', 0o644)
    changed = False
    for name, content in units(root, user).items():
        unit = Path('/etc/systemd/system') / name
        if unit.is_symlink() or not unit.is_file() or unit.read_bytes() != content.encode():
            atomic_write(unit, content.encode(), 0o644)
            changed = True
    if changed:
        ctl('daemon-reload')
    ctl('enable', 'sena-repo-updater.socket')
    ctl('restart' if changed or not SOCKET.is_socket() else 'start', 'sena-repo-updater.socket')


def _save(root: Path, grants: dict) -> None:
    atomic_write(root / ACCESS_FILE, json.dumps(grants).encode(), 0o644)


def _choose_admin(admins) -> int | None:
    # Standard input may be the installer itself (curl | sudo bash).
    try:
        with open('/dev/tty', 'w', encoding='utf-8') as out, open('/dev/tty', encoding='utf-8') as inp:
            out.write('请选择允许从客户端更新服务端的管理员：\n')
            for index, row in enumerate(admins, 1):
                name = ''.join(c if c.isprintable() else '?' for c in row['username'])
                out.write(f'  {index}. {name}\n')
            while True:
                out.write('输入序号，直接回车跳过：')
                out.flush()
                answer = inp.readline().strip()
                if not answer:
                    return None
                if answer.isdecimal() and len(answer) <= 8 and 1 <= int(answer) <= len(admins):
                    return admins[int(answer) - 1]['id']
    except OSError:
        return None


def _enroll(root: Path, data: Path, *, interactive: bool) -> str:
    state = read_record(ACCESS_FILE)
    # An empty record is an explicit revocation, not a fresh installation.
    if state not in (PENDING_FIRST, PENDING_CHOICE):
        return 'preserved'
    with database(data) as db:
        admins = db.execute(
            "SELECT id, username FROM users WHERE role='admin' AND status='active' ORDER BY id"
        ).fetchall()
        if not admins:
            return 'choice' if state == PENDING_CHOICE else 'waiting'
        if len(admins) == 1 and state == PENDING_FIRST:
            uid = admins[0]['id']
            digest = identity(db, uid)
            mode = 'first'
        else:
            _save(root, PENDING_CHOICE)
            if not interactive:
                return 'choice'
            fingerprints = {row['id']: identity(db, row['id']) for row in admins}
            uid = _choose_admin(admins)
            if uid is None:
                return 'choice'
            digest = identity(db, uid)
            if digest != fingerprints[uid]:
                raise UpdateError('管理员身份已变化，请重新选择')
            mode = 'selected'
        if not digest:
            raise UpdateError('管理员账号已失效')
        _save(root, {str(uid): digest})
        logger.info('Host update enrollment completed: mode=%s', mode)
        return 'granted'


def install_access(data: Path, *, interactive: bool = False, locked: bool = False) -> None:
    if in_docker() or not hasattr(os, 'geteuid') or os.geteuid() != 0:
        return
    root = install_root().resolve()
    if not (root / 'server/updater.py').is_file():
        return
    try:
        with (nullcontext(True) if locked else process_lock(root / '.install.lock')) as idle:
            if not idle:
                raise UpdateError('已有安装任务，请稍后重试')
            provision(root)
            if not (root / ACCESS_FILE).exists():
                _save(root, PENDING_FIRST)
            result = _enroll(root, data, interactive=interactive)
        echo({
            'granted': '已为管理员启用客户端更新。',
            'preserved': '已保留原有客户端更新授权及撤销记录。',
            'waiting': '初始化完成后将自动为首个管理员启用客户端更新。',
            'choice': '未选择管理员。请在交互终端重跑安装脚本，或使用 senacli update-access grant 指定账号。',
        }[result])
    except (UpdateError, OSError, subprocess.SubprocessError) as exc:
        reason = str(exc) if isinstance(exc, UpdateError) else type(exc).__name__
        echo(f'客户端更新尚未配置完成：{reason}。请检查部署环境后重跑安装脚本。', err=True)


def finish_initial_access(data: Path) -> str:
    root = install_root().resolve()
    with process_lock(root / '.install.lock') as idle:
        if not idle:
            raise UpdateError('安装任务尚未完成')
        if read_record(ACCESS_FILE) != PENDING_FIRST:
            return 'preserved'
        return _enroll(root, data, interactive=False)


async def enroll_legacy_upgrade(data: Path) -> None:
    # Older installed scripts start the new service before recording the new SHA.
    if not os.environ.get('INVOCATION_ID') or not hasattr(os, 'geteuid') or os.geteuid() != 0 or in_docker():
        return
    root = install_root().resolve()
    if (root / ACCESS_FILE).exists() or (root / 'server') != Path(__file__).resolve().parents[1]:
        return
    if not (root / 'server.prev/main.py').is_file() or not os.environ.get('SENA_VERSION'):
        return

    def recorded_version():
        meta = read_version_metadata()
        return source_version(meta.get('SOURCE_REF', ''), meta.get('SOURCE_SHA', ''))

    try:
        if recorded_version() == os.environ['SENA_VERSION']:
            return
        # A failed switch must be able to stop this service while the installer owns the lock.
        for _ in range(120):
            await asyncio.sleep(1)
            if (root / ACCESS_FILE).exists():
                return
            with process_lock(root / '.install.lock') as idle:
                if idle and recorded_version() == os.environ['SENA_VERSION']:
                    await asyncio.to_thread(install_access, data, locked=True)
                    return
        logger.warning('Update enrollment deferred: deployment did not finish in time')
    except OSError as exc:
        logger.warning('Update enrollment deferred: reason=%s', type(exc).__name__)


def cmd_access(args) -> int:
    if in_docker() or not hasattr(os, 'geteuid') or os.geteuid() != 0:
        fail('仅允许 Linux 宿主机部署者管理更新授权', 2)
    root = install_root().resolve()
    try:
        with process_lock(root / '.install.lock') as idle, database(Path(load_config().data_path)) as db:
            if not idle:
                raise UpdateError('更新正在执行，请等待完成')
            grants = read_record(ACCESS_FILE)
            if args.action == 'list':
                if grants in (PENDING_FIRST, PENDING_CHOICE):
                    echo('等待首次管理员初始化' if grants == PENDING_FIRST else '等待部署者选择管理员')
                    return 0
                if not grants:
                    echo('暂无已授权管理员')
                for uid, digest in grants.items():
                    user = db.execute('SELECT username FROM users WHERE id=?', (uid,)).fetchone()
                    valid = digest and digest == identity(db, int(uid))
                    echo(f"{user[0] if user else '已删除账号'}：{'已授权' if valid else '授权已失效'}")
                return 0
            user = db.execute('SELECT id FROM users WHERE username=?', (args.username,)).fetchone()
            if user is None:
                raise UpdateError('未找到该账号')
            uid = user[0]
            grants.pop('_pending', None)
            if args.action == 'grant':
                digest = identity(db, uid)
                if not digest:
                    raise UpdateError('只能授权已启用的管理员')
                provision(root)
                grants[str(uid)] = digest
            else:
                grants.pop(str(uid), None)
            _save(root, grants)
            audit('server.update.access', operation=args.action, count=len(grants))
            echo('已授权该管理员使用客户端更新' if args.action == 'grant' else '已撤销该账号的更新权限')
            return 0
    except UpdateError as exc:
        fail(str(exc), 2)
    except (OSError, subprocess.SubprocessError):
        fail('无法管理更新授权，请检查安装目录和 systemd 服务', 2)
