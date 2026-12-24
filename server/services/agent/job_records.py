from __future__ import annotations

import asyncio
import hashlib
import json
import threading
import time

from models.agent import AgentResult
from services.agent.covers import LEGACY_IMAGE_POLICY
from services.agent.game_scan import (
    GameScanState,
)
from services.agent.inventory import (
    inspect_file,
    inventory,
)
from services.agent.metadata import (
    SelectionError,
)
from services.agent.providers import ModelError
from services.agent.runtime import (
    AgentBudget,
    AgentConfigurationChanged,
)
from sqlalchemy import select


def fallback_details(error):
    if isinstance(error, AgentConfigurationChanged):
        return "config_fallback", "模型配置已变化，本项使用常规流程"
    if isinstance(error, AgentBudget):
        return "budget_fallback", f"{error}；本项转常规流程，不代表无法识别"
    if isinstance(error, ModelError):
        return "model_fallback", f"{error}；本项转常规流程"
    if isinstance(error, SelectionError):
        return 'validation_fallback', f'{error}；本项转常规流程'
    if isinstance(error, ValueError):
        return "validation_fallback", "智能体结果未通过校验，本项转常规流程"
    return (
        "source_fallback",
        f"文件或资料源处理失败（{type(error).__name__}），本项转常规流程",
    )


async def collect_inventory(runtime, root, source, ignored):
    stopped = threading.Event()
    progress = [None]
    kind = "补丁" if runtime.job.kind == "patch" else "游戏"
    location = "OpenList" if root.source_type == "openlist" else "本地"
    prefix = f"正在列举{location}{kind}目录"
    runtime.job.message = f"{prefix}，等待文件源响应；此阶段尚不调用模型"
    await runtime.session.commit()

    def report(directories, entries, files):
        progress[0] = (directories, entries, files)

    worker = asyncio.create_task(
        asyncio.to_thread(
            inventory,
            root,
            source,
            ignored,
            on_progress=report,
            stop_requested=stopped.is_set,
        )
    )
    last = None
    try:
        while True:
            done, _ = await asyncio.wait({worker}, timeout=1)
            await runtime.check()
            current = progress[0]
            if current is not None and current != last:
                directories, entries, files = current
                runtime.job.message = (
                    f"{prefix}：已遍历 {directories} 个目录、{entries} 个条目，"
                    f"发现 {files} 个候选文件；清单完成后开始模型分析"
                )
                await runtime.session.commit()
                last = current
            if done:
                return worker.result()
    except BaseException:
        stopped.set()
        try:
            await asyncio.shield(worker)
        except BaseException:
            pass
        raise


def fingerprint(data, settings):
    public = settings.model_dump(
        exclude={"api_key", "proxy_password", "proxy_username", "proxy_url", "background_preference"}
    )
    return hashlib.sha256(
        json.dumps(
            [data, public], sort_keys=True, ensure_ascii=False, default=str
        ).encode()
    ).hexdigest()


async def record(runtime, key, digest, status, summary, data=None):
    await runtime.session.refresh(runtime.job)
    data = dict(data or {})
    scan = getattr(runtime, 'game_scan', None)
    if scan is not None and str(key) == str(scan.game.id) and not status.startswith('nsfw_'):
        stages = {kind: scan.data.get(kind, {}) for kind in ('cover', 'background')}
        missing = [kind for kind in stages if not scan.image_reference(kind)]
        missing.extend(field for field in ('description', 'developer') if not getattr(scan.game, field))
        issues = {kind: stage['pending'] for kind, stage in stages.items() if stage.get('pending')}
        if missing:
            data['missing_fields'] = missing
        if issues:
            data['artwork_issues'] = issues
        if stages['background'].get('checks'):
            data['background_checks'] = stages['background']['checks']
        if status in ('applied', 'cached') and (missing or issues):
            status = 'partial'
        if scan.platform_error or any(stage.get('issue') == 'failed' for stage in stages.values()):
            data['outcome'] = 'failed'
        elif status == 'partial':
            data['outcome'] = 'review' if any(stage.get('issue') == 'review' for stage in stages.values()) else 'incomplete'
        if scan.data.get('metadata_retry_at'):
            data['metadata_retry_at'] = scan.data['metadata_retry_at']
        if status in ('applied', 'cached') and not scan.platform_error and not runtime.job.request.get('artwork'):
            scan.data['applied_digest'] = legacy_game_digest(scan.game, scan.versions, runtime.settings)
        elif status not in ('applied', 'cached'):
            scan.data.pop('applied_digest', None)
        data['scan_state'] = scan.data
        data['game_id'] = scan.game.id
        uncertain = len(scan.data.get('platforms', {}))
        if uncertain:
            data['unconfirmed_platforms'] = uncertain
            summary += f'；{uncertain} 个版本缺少平台证据，保留暂定分类'
        digest = scan.key
        if scan.platform_error:
            summary += f'；版本平台待重试：{scan.platform_error}'
            data['fallback_completed'] = False
            if status in ('applied', 'cached'):
                status = 'partial'
        deferred = runtime.model_attempts.deferred
        if deferred and status in ('model_fallback', 'partial'):
            data.update(model_retry_at=dict(deferred), fallback_completed=False)
            if 'retry_at' not in data:
                summary += '；相同输入的 HTTP 400 已进入 24 小时冷却，可手动重试'
        image_waits = {kind: scan.data[kind]['retry_at'] for kind in ('cover', 'background')
                       if scan.data.get(kind, {}).get('retry_at', 0) > time.time()}
        if image_waits:
            data['image_retry_at'] = image_waits
    current = runtime.job.current_item or {}
    if current.get("kind") == "directory":
        data.update(item_kind="directory", root_id=current["key"])
    elif current.get("key") == str(key):
        data.update(item_kind=current["kind"])
        data.setdefault("name", current["name"])
        if not status.startswith("nsfw_"):
            runtime.job.current_item = None
    runtime.session.add(
        AgentResult(
            job_id=runtime.job.id,
            key=str(key)[:1024],
            fingerprint=digest,
            status=status,
            summary=summary[:2000],
            data=data,
        )
    )
    runtime.job.message = summary[:500]
    await runtime.session.commit()
    history = getattr(runtime, 'cover_history', None)
    if history is not None and 'cover_decision' in data:
        history.observe(runtime.job.id, data.get('source'), data.get('name'), data['cover_decision'], data.get('cover_checks'), status)


async def start_item(runtime, kind, key, name):
    runtime.job.current_item = {"kind": kind, "key": str(key), "name": str(name)}
    runtime.job.message = "正在扫描目录" if kind == "directory" else "正在分析条目"
    await runtime.session.commit()


async def cached(runtime, digest, game=None):
    if runtime.job.request.get("retry"):
        return None
    if game is not None:
        state = await runtime.session.scalar(select(AgentResult.data).where(
            AgentResult.fingerprint == GameScanState.result_key(game)
        ).order_by(AgentResult.id.desc()).limit(1))
        if state and state.get('scan_state', {}).get('applied_digest') == digest:
            return True
    return (
        await runtime.session.execute(
            select(AgentResult)
            .where(AgentResult.fingerprint == digest, AgentResult.status == "applied")
            .order_by(AgentResult.id.desc())
            .limit(1)
        )
    ).scalar_one_or_none()


async def inspect_tool(root, source, batch, settings, args):
    index = args.get("file")
    item = next((f for f in batch if f["id"] == index), None)
    if item is None:
        return {"error": "Unknown inventory ID"}
    return await inspect_file(root, source, item, settings)


def legacy_game_digest(game, versions, settings):
    state = [
        *([settings.background_preference] if not game.bg_path or settings.update_mode == "overwrite" else []),
        LEGACY_IMAGE_POLICY
        if settings.portrait
        and (not game.cover_path or settings.update_mode == "overwrite")
        else "single-portrait-v1",
        game.id,
        game.name,
        game.cover_path,
        game.bg_path,
        game.is_nsfw,
        game.nsfw_manual,
        game.nsfw_image_checked,
        game.description,
        game.developer,
        game.alias,
        [
            (v.file_path, v.file_size, v.platform, v.platform_is_fallback)
            for v in versions
        ],
    ]
    return fingerprint(state, settings)
