"""Remote update controls. Only the local systemd worker can install a release."""

from __future__ import annotations

import json
import logging
import platform
import socket
import time
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException, Request
from starlette.responses import JSONResponse

from api.auth import require_admin, require_request_session
from services.host_install import read_version_metadata
from services.versions import installed_version
from config import load_config
from models.user import User
from services import server_update as updates

logger = logging.getLogger(__name__)
router = APIRouter(prefix='/api/server-update', tags=['server-update'])


class MaintenanceGate:
    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if (scope['type'] != 'http' or scope['method'] in ('GET', 'HEAD', 'OPTIONS')
                or scope['path'] == '/api/server-update/start'):
            return await self.app(scope, receive, send)
        with updates.write_lease() as idle:
            if not idle:
                response = JSONResponse({'detail': '服务端正在更新，请稍后重试'}, status_code=503)
                return await response(scope, receive, send)
            return await self.app(scope, receive, send)


def _access(user: User, request: Request) -> int:
    session = require_request_session(request, user)
    with updates.database(Path(load_config().data_path)) as db:
        if not updates.authorized(db, user.id, session.id):
            logger.warning('Server update access denied: missing or expired host grant')
            raise HTTPException(403, '服务端更新需要部署者单独授权')
    return session.id


@router.get('/status')
def status(request: Request, user: User = Depends(require_admin)):
    mode = updates.deployment()
    base = dict(deployment=mode, version=installed_version(read_version_metadata()), arch=platform.machine())
    if mode == 'docker':
        return base
    try:
        _access(user, request)
        sha, channel = updates.installed()
        task = updates.latest_task()
        data = Path(load_config().data_path)
        with updates.database(data) as db:
            busy = updates.active_jobs(db)
        if mode == 'systemd' and not (task and task['status'] == 'running'):
            for name in ('.scan.lock', '.restore.lock', '.agent-jobs.lock'):
                with updates.write_lease(data / name) as idle:
                    busy = busy or not idle
        return dict(**base, current_sha=sha, channel=channel, task=task, busy=busy, server_time=int(time.time()))
    except updates.UpdateError as exc:
        raise HTTPException(503, str(exc)) from None


@router.get('/check')
def check(request: Request, channel: updates.Channel | None = None, refresh: bool = False,
          user: User = Depends(require_admin)):
    try:
        _access(user, request)
        if updates.deployment() != 'systemd':
            raise HTTPException(409, '当前部署方式不支持在线更新')
        sha, stored = updates.installed()
        target = updates.preview(channel or stored, sha, refresh=refresh)
        return dict(current_sha=sha, target=target)
    except updates.UpdateError as exc:
        raise HTTPException(503, str(exc)) from None


def submit(command: updates.LocalRequest) -> dict:
    try:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(12)
            client.connect(str(updates.SOCKET))
            client.sendall(command.model_dump_json().encode() + b'\n')
            with client.makefile('rb') as response:
                reply = json.loads(response.readline(4096))
        if 'error' in reply:
            raise updates.UpdateError(reply['error'])
        return reply['task']
    except (OSError, ValueError, KeyError, TypeError):
        raise HTTPException(503, '未收到更新服务确认，请先刷新状态再重试') from None


@router.post('/start', status_code=202)
def start(body: updates.UpdateRequest, request: Request, user: User = Depends(require_admin)):
    try:
        session = _access(user, request)
        if updates.deployment() != 'systemd':
            raise updates.UpdateError('此部署方式不能从客户端安装更新')
        if (updates.latest_task() or {}).get('status') == 'running':
            raise updates.UpdateError('已有服务端更新正在进行，请刷新进度')
        with updates.write_lease() as idle, updates.database(Path(load_config().data_path)) as db:
            if not idle or updates.active_jobs(db):
                raise updates.UpdateError(updates.BUSY)
        current, _ = updates.installed()
        updates.validate_target(body, updates.preview(body.channel, current))
        task = submit(updates.LocalRequest(**body.model_dump(), actor=user.id, session=session))
    except updates.UpdateError as exc:
        logger.warning('Server update rejected: channel=%s reason=%s', body.channel, exc)
        raise HTTPException(409, str(exc)) from None
    logger.info('Server update accepted: task=%s channel=%s sha=%s', task['id'], body.channel, body.target_sha[:7])
    return {'task': task}
