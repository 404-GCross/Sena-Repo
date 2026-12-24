"""Release discovery and deployment policy shared by the API and the local updater."""

from __future__ import annotations

import hashlib
import json
import logging
import os
import re
import socket
import sqlite3
import tempfile
import time
from contextlib import closing, contextmanager
from pathlib import Path
from typing import Literal

import httpx
from pydantic import BaseModel, ConfigDict, Field

from services.host_install import DEFAULT_GH_MIRROR, gh_mirror_base, in_docker, install_root, read_version_metadata
from services.versions import project_version, source_version

logger = logging.getLogger(__name__)
Channel = Literal['dev', 'beta', 'release']
REPO = '404-GCross/Sena-Repo'
SOURCE = f'https://github.com/{REPO}.git'
SOCKET = Path('/run/sena-repo-updater.sock')
ACCESS_FILE = '.update-access.json'
PENDING_FIRST = {'_pending': 'first'}
INITIALIZE = b'initial-admin\n'
SHA = r'^[0-9a-f]{40}$'
BUSY = '已有扫描、刮削、备份、恢复或其他写入任务，请稍后再试'


class UpdateError(Exception):
    pass


class UpdateRequest(BaseModel):
    model_config = ConfigDict(extra='forbid', strict=True)
    channel: Channel
    current_sha: str = Field(pattern=SHA)
    target_sha: str = Field(pattern=SHA)
    target_version: str = Field(pattern=r'^(dev-[a-f0-9]{7}|v[0-9][0-9A-Za-z.+-]{1,126})$')


class LocalRequest(UpdateRequest):
    actor: int = Field(gt=0)
    session: int = Field(gt=0)


def atomic_write(path: Path, content: bytes, mode: int = 0o600) -> None:
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=f'.{path.name}-')
    try:
        with os.fdopen(fd, 'wb') as f:
            f.write(content)
            f.flush()
            os.fchmod(f.fileno(), mode)
            os.fsync(f.fileno())
        os.replace(name, path)
    finally:
        Path(name).unlink(missing_ok=True)


def read_record(name: str) -> dict:
    path = install_root() / name
    try:
        if path.is_symlink():
            raise UpdateError('更新配置路径异常')
        value = json.loads(path.read_text(encoding='utf-8'))
        if not isinstance(value, dict):
            raise ValueError()
        return value
    except FileNotFoundError:
        return {}
    except (OSError, ValueError):
        raise UpdateError('更新配置不可用，请联系部署者') from None


@contextmanager
def database(data: Path):
    path = data / 'sena_repo.db'
    if not path.is_file() or path.is_symlink():
        raise UpdateError('找不到可用的服务端数据库')
    try:
        with closing(sqlite3.connect(path.as_uri() + '?mode=ro', uri=True, timeout=3)) as db:
            db.row_factory = sqlite3.Row
            yield db
    except sqlite3.Error:
        raise UpdateError('读取数据库失败，请检查任务状态或联系部署者') from None


def identity(db: sqlite3.Connection, uid: int) -> str:
    # Do not transfer a host grant to a reused ID, a reset password or a new login binding.
    row = db.execute("""SELECT id, created_at, username, password_hash, salt, password_set
                        FROM users WHERE id=? AND role='admin' AND status='active'""", (uid,)).fetchone()
    if row is None:
        return ''
    bindings = db.execute('''SELECT provider, subject, oauth_user_id FROM user_oauth_bindings
                             WHERE user_id=? ORDER BY provider''', (uid,))
    return hashlib.sha256(json.dumps([tuple(row), *map(tuple, bindings)]).encode()).hexdigest()


def authorized(db: sqlite3.Connection, uid: int, session_id: int | None = None) -> bool:
    grant = read_record(ACCESS_FILE).get(str(uid))
    if not grant or grant != identity(db, uid):
        return False
    if session_id is None:
        return True
    return db.execute('''SELECT 1 FROM user_sessions WHERE id=? AND user_id=?
                         AND revoked_at IS NULL AND julianday(expires_at) > julianday('now')''',
                      (session_id, uid)).fetchone() is not None


def notify_initial_admin() -> None:
    # Only signal a committed setup. The root worker selects the identity from its own database.
    try:
        if in_docker() or not SOCKET.is_socket() or read_record(ACCESS_FILE) != PENDING_FIRST:
            return
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(8)
            client.connect(str(SOCKET))
            client.sendall(INITIALIZE)
            with client.makefile('rb') as response:
                reply = json.loads(response.readline(512))
        result = reply.get('enrollment') if isinstance(reply, dict) else None
        if result in ('granted', 'preserved', 'choice'):
            logger.info('Initial update authorization: status=%s', result)
        else:
            logger.warning('Initial update authorization pending: worker declined')
    except (OSError, UpdateError, ValueError) as exc:
        logger.warning('Initial update authorization pending: reason=%s', type(exc).__name__)


def active_jobs(db: sqlite3.Connection) -> bool:
    for table in ('agent_jobs', 'scrape_jobs'):
        query = f"SELECT 1 FROM {table} WHERE lower(status) IN ('pending','running','stopping') LIMIT 1"
        if db.execute(query).fetchone():
            return True
    return False


@contextmanager
def write_lease(path: Path | None = None):
    # Hold the shared lock for the entire HTTP write, including streamed uploads.
    path = path or install_root() / '.update-gate'
    if not path.exists():
        yield True
        return
    import fcntl
    with path.open('rb') as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
        else:
            yield True


def latest_task() -> dict | None:
    task = read_record('.update-state.json')
    if not task:
        return None
    if task.get('status') == 'running':
        # Only the install lock spans the download and staging phases.
        with write_lease(install_root() / '.install.lock') as idle:
            if idle:
                task = read_record('.update-state.json')
                if task.get('status') == 'running':
                    task.update(status='failed', message='更新任务意外中断，请部署者检查服务状态')
    return task


def deployment() -> str:
    if in_docker():
        return 'docker'
    if not Path('/run/systemd/system').is_dir() or not SOCKET.is_socket():
        return 'unsupported'
    return 'systemd'


def installed() -> tuple[str, str]:
    meta = read_version_metadata()
    sha = meta.get('SOURCE_SHA', '')
    channel = meta.get('SOURCE_CHANNEL', '')
    if not re.fullmatch(SHA, sha) or channel not in ('dev', 'release', 'beta'):
        raise UpdateError('未找到有效的安装版本或通道，请使用 senacli 更新一次')
    source = meta.get('SOURCE_URL', '').removeprefix(DEFAULT_GH_MIRROR)
    if gh_mirror_base():
        source = source.removeprefix(gh_mirror_base().rstrip('/') + '/')
    if source.removesuffix('.git') != SOURCE.removesuffix('.git'):
        raise UpdateError('当前为自定义更新源，请由部署者在本机更新')
    return sha, channel


def _notes(body: str) -> str:
    text = re.split(r'^## 下载', body, flags=re.M)[0]
    chunks = re.split(r'^## (?:本次更新|最近更新|更新内容).*$', text, maxsplit=1, flags=re.M)
    text = re.sub(r'\[([^\]]+)\]\([^)]+\)', r'\1', chunks[-1])
    text = re.sub(r'(?m)^#{1,5} +', '', text).replace('`', '').replace('**', '')
    return text.strip()[:1800]


def resolve_release(channel: Channel, current: str) -> dict:
    """Resolve the published tag, never an unbuilt main branch or a client-supplied ref."""
    try:
        with httpx.Client(base_url=f'https://api.github.com/repos/{REPO}/', timeout=12,
                          headers={'Accept': 'application/vnd.github+json', 'User-Agent': 'SenaRepo-Updater'}) as client:
            def get(path):
                return client.get(path).raise_for_status().json()

            if channel == 'dev':
                release = get('releases/tags/dev-release')
                tag = 'dev-release'
            else:
                releases = get('releases?per_page=100')
                candidates = []
                for row in releases:
                    tag = row['tag_name']
                    if not tag.startswith('v') or not project_version(tag) or row.get('draft'):
                        continue
                    if ('-' in tag.split('+')[0]) == (channel == 'beta'):
                        candidates.append(row)
                if not candidates:
                    raise UpdateError('此通道暂无已发布版本，请选择其他通道')
                release = max(candidates, key=lambda r: r['published_at'])
                tag = release['tag_name']
            if release['tag_name'] != tag or release.get('draft') or not release.get('published_at'):
                raise UpdateError('目标版本尚未发布')
            obj = get(f'git/ref/tags/{tag}')['object']
            if obj['type'] == 'tag' and re.fullmatch(SHA, obj['sha']):
                obj = get(f"git/tags/{obj['sha']}")['object']
            sha = obj['sha']
            if obj['type'] != 'commit' or not re.fullmatch(SHA, sha):
                raise UpdateError('更新源没有提供有效的版本编号')
            version = source_version(tag, sha)
            if channel == 'dev' and version not in release['name']:
                raise UpdateError('开发版正在发布，请稍后重新检查')
            blocked = ''
            if current != sha:
                comparison = get(f'compare/{current}...{sha}?per_page=1')
                if comparison['status'] != 'ahead':
                    blocked = '目标版本较旧或历史不兼容，不能在线降级'
            return dict(version=version, sha=sha, channel=channel, date=release['published_at'],
                        notes=_notes(release.get('body') or ''), blocked=blocked)
    except (httpx.HTTPError, ValueError, TypeError, AttributeError, KeyError) as exc:
        logger.warning('Release check failed: channel=%s reason=%s', channel, type(exc).__name__)
        raise UpdateError('无法核实官方发布版本，请检查服务器网络或稍后重试') from None


_cache: dict[tuple[str, str], tuple[float, dict]] = {}


def preview(channel: Channel, current: str, *, refresh: bool = False) -> dict:
    key = channel, current
    cached = _cache.get(key)
    if cached is None or time.monotonic() - cached[0] > (30 if refresh else 900):
        _cache[key] = time.monotonic(), resolve_release(channel, current)
    return _cache[key][1]


def validate_target(request: UpdateRequest, target: dict) -> None:
    current, channel = installed()
    if (current != request.current_sha or target['channel'] != request.channel
            or target['sha'] != request.target_sha or target['version'] != request.target_version):
        raise UpdateError('版本已变化，请重新检查并确认')
    if target['blocked']:
        raise UpdateError(target['blocked'])
    if current == target['sha'] and channel == request.channel:
        raise UpdateError('服务端已是最新版本')
