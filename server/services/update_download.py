"""Fetch only the pinned commit's server tree and version file."""

from __future__ import annotations

import logging
import os
import re
import selectors
import signal
import subprocess
import tempfile
import time
from pathlib import Path
from typing import Callable

from services.host_install import mirror_candidates
from services.server_update import SHA, SOURCE, UpdateError

logger = logging.getLogger('sena.updater')
STALL_SECONDS = 10
SOURCE_TIMEOUT = 60
GIT = ['git', '-c', 'http.version=HTTP/1.1', '-c', 'http.lowSpeedLimit=1024',
       '-c', f'http.lowSpeedTime={STALL_SECONDS}', '-c', 'fetch.unpackLimit=1']
_PROGRESS = re.compile(
    rb'(?:Receiving|Unpacking) objects:\s+\d+% \((\d+)/(\d+)\)'
    rb'(?:, ([\d.]+) (bytes|KiB|MiB|GiB)(?: \| ([\d.]+) (bytes|KiB|MiB|GiB)/s)?)?'
)
_UNITS = {b'bytes': 1, b'KiB': 1024, b'MiB': 1024**2, b'GiB': 1024**3}


class TransferError(Exception):
    pass


class ConnectionDropped(TransferError):
    pass


def _failure(line: bytes) -> TransferError | None:
    if b'Operation too slow' in line:
        return TransferError(f'连续 {STALL_SECONDS} 秒传输过慢')
    if b'filtering not recognized' in line:
        return TransferError('来源不支持精简下载')
    if b'Could not resolve host' in line:
        return TransferError('无法解析更新源域名')
    if b'certificate verification failed' in line or b'SSL certificate problem' in line:
        return TransferError('更新源证书校验失败')
    if any(marker in line for marker in (b'GnuTLS', b'SSL_connect', b'early EOF', b'Connection reset',
                                         b'remote end hung up', b'Failed to connect', b'curl 18 ')):
        return ConnectionDropped('网络连接中断')
    if status := re.search(rb'(?:HTTP |returned error: )([45][0-9]{2})\b', line):
        code = int(status[1])
        return (ConnectionDropped if code >= 500 else TransferError)(f'来源返回 HTTP {code}')
    return None


def _stats(line: bytes) -> dict:
    match = _PROGRESS.match(line)
    if not match:
        return {}
    done, total, size, unit, rate, rate_unit = match.groups()
    stats = {'done': int(done), 'total': int(total)}
    if size:
        stats['bytes'] = int(float(size) * _UNITS[unit])
    if rate:
        stats['speed'] = int(float(rate) * _UNITS[rate_unit])
    return stats


def _transfer(repo: Path, env: dict, args: list[str], deadline: float, report: Callable, stdin=None) -> None:
    # Git's HTTP helper and index-pack can outlive the parent on subprocess.run timeout.
    with subprocess.Popen(GIT + args, cwd=repo, env=env, start_new_session=True,
                          stdin=stdin or subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                          stderr=subprocess.PIPE) as proc, selectors.DefaultSelector() as events:
        try:
            events.register(proc.stderr, selectors.EVENT_READ)
            pending = b''
            last = time.monotonic()
            previous = None
            while True:
                now = time.monotonic()
                if now >= deadline:
                    raise TransferError(f'单个来源超过 {SOURCE_TIMEOUT} 秒')
                if now - last >= STALL_SECONDS:
                    raise TransferError(f'连续 {STALL_SECONDS} 秒无传输进展')
                if not events.select(min(deadline - now, STALL_SECONDS - (now - last))):
                    continue
                chunk = os.read(proc.stderr.fileno(), 16384)
                if not chunk:
                    break
                *lines, pending = re.split(rb'[\r\n]', pending + chunk)
                pending = pending[-1024:]
                for line in lines:
                    if problem := _failure(line):
                        raise problem
                    stats = _stats(line)
                    if stats and stats != previous:
                        last = time.monotonic()
                        previous = stats
                        report(**stats)
            if proc.wait(timeout=max(0, deadline - time.monotonic())):
                raise TransferError('Git 连接或传输失败')
        finally:
            if proc.poll() is None:
                try:
                    os.killpg(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass


def _fetch_source(repo: Path, remote: str, sha: str, report: Callable, deadline: float) -> Path:
    env = dict(os.environ, LC_ALL='C', GIT_TERMINAL_PROMPT='0', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL=os.devnull, GIT_NO_LAZY_FETCH='1')

    def local(*args):
        return subprocess.run([*GIT, *args], cwd=repo, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, timeout=10, check=True).stdout

    repo.mkdir()
    local('init', '-q')
    local('remote', 'add', 'origin', remote)
    common = ['fetch', '--progress', '--filter=blob:none', '--no-tags', '--no-recurse-submodules']
    _transfer(repo, env, [*common, '--depth=1', 'origin', sha], deadline,
              lambda **stats: report('manifest', **stats))
    if local('rev-parse', 'FETCH_HEAD').strip() != sha.encode():
        raise UpdateError('下载的提交与确认版本不一致')
    entries = local('ls-tree', '-rz', sha, '--', 'server', 'VERSION').split(b'\0')
    blobs = {}
    for entry in filter(None, entries):
        meta, _, filename = entry.partition(b'\t')
        mode, kind, oid = meta.split()
        if (kind != b'blob' or mode not in (b'100644', b'100755')
                or not (filename == b'VERSION' or filename.startswith(b'server/'))):
            raise UpdateError('更新文件类型不受支持')
        blobs[oid] = None
    if not blobs:
        raise UpdateError('目标提交缺少服务端源码')
    report('objects', done=0, total=len(blobs))
    # Batch the missing blobs; a lazy checkout can issue one HTTP request per file.
    with tempfile.TemporaryFile() as ids:
        ids.write(b'\n'.join(blobs) + b'\n')
        ids.seek(0)
        _transfer(repo, env, [*common, '--stdin', '--no-write-fetch-head', 'origin'], deadline,
                  lambda **stats: report('objects', **stats), ids)
    size = sum(file.stat().st_size for file in (repo / '.git/objects/pack').glob('*.pack'))
    report('verify', done=len(blobs), total=len(blobs), bytes=size)
    _transfer(repo, env, ['checkout', '-q', sha, '--', 'server', 'VERSION'], deadline,
              lambda **stats: report('verify', **stats))
    source = repo / 'server'
    required = ('main.py', 'updater.py', 'install.sh', 'requirements.txt')
    if not (repo / 'VERSION').is_file() or not all((source / name).is_file() for name in required):
        raise UpdateError('目标版本不支持远程更新，请由部署者在本机操作')
    return source


def fetch(directory: Path, sha: str, progress: Callable | None = None) -> Path:
    if not re.fullmatch(SHA, sha):
        raise UpdateError('目标提交无效')
    sources = [SOURCE, *mirror_candidates(SOURCE)]
    retry = ''
    for index, remote in enumerate(sources, 1):
        source = 'official' if index == 1 else 'mirror'
        deadline = time.monotonic() + SOURCE_TIMEOUT
        reconnect = ''

        def report(action, **stats):
            if progress:
                progress(dict(source=source, attempt=index, attempts=len(sources), action=action,
                              retry=retry, reconnect=reconnect, **stats))

        report('manifest')
        try:
            try:
                return _fetch_source(directory / f'source-{index}', remote, sha, report, deadline)
            except ConnectionDropped as exc:
                if time.monotonic() >= deadline:
                    raise
                reconnect = str(exc)
                logger.warning('Update download reconnecting: source=%s reason=%s', source, reconnect)
                report('manifest')
                return _fetch_source(directory / f'reconnect-{index}', remote, sha, report, deadline)
        except FileNotFoundError:
            raise UpdateError('找不到 Git，请部署者检查安装环境') from None
        except (TransferError, subprocess.SubprocessError) as exc:
            reason = str(exc) if isinstance(exc, TransferError) else 'Git 操作超时或失败'
            logger.warning('Update download failed: source=%s attempt=%d reason=%s', source, index, reason)
            label = '官方源' if index == 1 else '镜像源'
            retry = f'{label}：{reason}'
    raise UpdateError(f'服务端源码下载失败。{retry}，请检查服务器网络后重试')
