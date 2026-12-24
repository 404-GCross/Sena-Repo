"""Host-only enrollment of the socket-activated server updater."""

from __future__ import annotations

import json
import os
import re
import subprocess
from pathlib import Path

from cli.common import DEFAULT_ENV_FILE, audit, echo, fail, in_docker, install_root
from config import load_config
from services.server_update import SOCKET, UpdateError, atomic_write, database, identity, installed, read_record
from utils.process_lock import process_lock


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
    for name, content in units(root, user).items():
        atomic_write(Path('/etc/systemd/system') / name, content.encode(), 0o644)
    ctl('daemon-reload')
    ctl('enable', 'sena-repo-updater.socket')
    ctl('restart', 'sena-repo-updater.socket')


def cmd_access(args) -> int:
    if in_docker() or not hasattr(os, 'geteuid') or os.geteuid() != 0:
        fail('仅允许 Linux 宿主机部署者管理更新授权', 2)
    root = install_root().resolve()
    try:
        with process_lock(root / '.install.lock') as idle, database(Path(load_config().data_path)) as db:
            if not idle:
                raise UpdateError('更新正在执行，请等待完成')
            grants = read_record('.update-access.json')
            if args.action == 'list':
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
            if args.action == 'grant':
                digest = identity(db, uid)
                if not digest:
                    raise UpdateError('只能授权已启用的管理员')
                provision(root)
                grants[str(uid)] = digest
            else:
                grants.pop(str(uid), None)
            atomic_write(root / '.update-access.json', json.dumps(grants).encode(), 0o644)
            audit('server.update.access', operation=args.action, count=len(grants))
            echo('已授权该管理员使用客户端更新' if args.action == 'grant' else '已撤销该账号的更新权限')
            return 0
    except UpdateError as exc:
        fail(str(exc), 2)
    except (OSError, subprocess.SubprocessError):
        fail('无法管理更新授权，请检查安装目录和 systemd 服务', 2)
