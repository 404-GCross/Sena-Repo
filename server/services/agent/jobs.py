from __future__ import annotations

import asyncio
import logging
import time
from collections import Counter
from datetime import datetime

import database
import httpx
from config import load_config
from models.agent import AgentJob, AgentResult
from models.file_source import FileSource
from models.game import Game
from models.root_directory import RootDirectory
from services.agent.discovery import discover_root
from services.agent.game_jobs import scrape_game
from services.agent.job_records import collect_inventory, record, start_item
from services.agent.patch_jobs import patch_scan
from services.agent.runtime import (
    AgentStopped,
    Runtime,
)
from services.agent.settings import load_settings
from services.file_source import (
    SourceUnavailable,
)
from services.importer import (
    clear_scanned_games,
    guard_empty_root,
    read_root_snapshot,
)
from services.library_identity import (
    reconcile_library,
)
from services.scanner import (
    get_ignore_paths,
)
from services.task_stop import TaskStopped, stop_scope
from sqlalchemy import func, select, update
from sqlalchemy.orm import selectinload
from utils.process_lock import process_lock, scan_lock_path

logger = logging.getLogger(__name__)


_tasks: dict[int, asyncio.Task] = {}


async def run_job(job_id):
    with stop_scope(("agent", job_id)):
        return await _run_job(job_id)


async def _run_job(job_id):
    started_at = time.monotonic()
    counts = Counter()
    async with database._session_factory() as session:
        job = await session.get(AgentJob, job_id)
        if job is None or job.status not in {'pending', 'running'}:
            return job.status if job else None
        config = load_config()
        try:
            with process_lock(
                scan_lock_path(config.data_path), blocking=False
            ) as acquired:
                if not acquired:
                    raise ValueError("扫描或恢复正在运行，请稍后重试")
                settings, revision = await load_settings(session)
                runtime = Runtime(session, job, settings, revision)
                counts = runtime.scan_counts
                await runtime.check()
                started = await session.execute(
                    update(AgentJob)
                    .where(
                        AgentJob.id == job_id,
                        AgentJob.status.in_(["pending", "running"]),
                        AgentJob.cancel_requested.is_(False),
                    )
                    .values(status="running")
                )
                if not started.rowcount:
                    raise AgentStopped()
                await session.commit()
                preflight = {}
                if job.request.get("clear_existing"):
                    await runtime.check(model=True)
                    if not settings.model.strip():
                        raise ValueError("模型尚未配置，未执行清空")
                    root_query = select(RootDirectory)
                    if job.request.get("root_ids"):
                        root_query = root_query.where(
                            RootDirectory.id.in_(job.request["root_ids"])
                        )
                    selected_roots = (await session.scalars(root_query)).all()
                    found_roots = {r.id for r in selected_roots}
                    if not found_roots or (
                        job.request.get("root_ids")
                        and found_roots != set(job.request["root_ids"])
                    ):
                        raise ValueError("游戏库目录已变化，未执行清空")
                    ignored = await get_ignore_paths(session)
                    from services.scan_settings import load_scan_settings

                    load_scan_settings(config)
                    for root in selected_roots:
                        source = (
                            await session.get(FileSource, root.source_id)
                            if root.source_id
                            else None
                        )
                        await start_item(runtime, "directory", root.id, root.path)
                        items = await collect_inventory(runtime, root, source, ignored)
                        await guard_empty_root(
                            root.id,
                            any(
                                i["archive"] or i["path"].lower().endswith(".exe")
                                for i in items
                            ),
                            session,
                        )
                        preflight[root.id] = (
                            items,
                            await read_root_snapshot(root, config, session),
                        )
                    await runtime.check()
                    cleared = await clear_scanned_games(
                        session, sorted(found_roots)
                    )
                    # Commit the clear and its consumed flag together: retries must not clear twice.
                    job.request = {
                        **job.request,
                        "clear_existing": False,
                        "retry": True,
                    }
                    job.message = f"已清理 {cleared} 个可重建条目，开始智能重扫；手动和锁定条目已保留"
                    session.add(
                        AgentResult(
                            job_id=job_id,
                            key="library",
                            fingerprint="",
                            status="cleared",
                            summary=job.message,
                            data={"cleared_games": cleared},
                        )
                    )
                    await session.commit()
                if job.kind == "patch":
                    await patch_scan(runtime)
                else:
                    from services.scan_settings import load_scan_settings

                    load_scan_settings(config)
                    if job.kind == "game" and not job.request.get("game_ids"):
                        query = select(RootDirectory)
                        if job.request.get("root_ids"):
                            query = query.where(
                                RootDirectory.id.in_(job.request["root_ids"])
                            )
                        failed_roots = []
                        ids = [r.id for r in (await session.scalars(query)).all()]
                        for rid in ids:
                            try:
                                root = await session.get(RootDirectory, rid)
                                if root is None:
                                    raise SourceUnavailable('根目录配置已变化')
                                await start_item(runtime, "directory", rid, root.path)
                                await discover_root(runtime, root, preflight.get(rid))
                            except SourceUnavailable as exc:
                                await session.rollback()
                                await record(runtime, rid, '', 'review', str(exc))
                                failed_roots.append(rid)
                        if failed_roots:
                            raise SourceUnavailable(f'目录 {failed_roots} 未完整扫描，已停止本轮后续阶段')
                    query = select(Game.id, Game.name, Game.root_id).where(Game.is_deleted.is_(False)).order_by(Game.id)
                    if job.kind == "game":
                        query = query.where(
                            Game.root_id.in_(
                                select(RootDirectory.id).where(
                                    RootDirectory.enable_batch_scrape.is_(True)
                                )
                            )
                        )
                    if job.request.get("root_ids"):
                        query = query.where(Game.root_id.in_(job.request["root_ids"]))
                    if job.request.get("game_ids"):
                        query = query.where(Game.id.in_(job.request["game_ids"]))
                    selected = (await session.execute(query)).all()
                    plan = {row.id: row.name for row in selected}
                    job.item_plan = {str(key): name for key, name in plan.items()}
                    job.current_item = None
                    await session.commit()
                    session.expire(job, ["item_plan"])
                    config.covers_path.mkdir(parents=True, exist_ok=True)
                    async with httpx.AsyncClient(
                        timeout=30, proxy=config.proxy or None, trust_env=False
                    ) as client:
                        for game_id in plan:
                            await runtime.check()
                            try:
                                game = (
                                    await session.execute(
                                        select(Game)
                                        .where(
                                            Game.id == game_id,
                                            Game.is_deleted.is_(False),
                                        )
                                        .options(selectinload(Game.company))
                                    )
                                ).scalar_one_or_none()
                                await start_item(runtime, "game", game_id, game.name if game else plan[game_id])
                                if game is None or game.metadata_locked:
                                    await record(runtime, game_id, "", "skipped", "条目已移除" if game is None else "条目已锁定，保留现有资料")
                                    continue
                                await scrape_game(runtime, game, client)
                            except AgentStopped:
                                raise
                            except Exception as exc:
                                await session.rollback()
                                await record(
                                    runtime,
                                    game_id,
                                    "",
                                    "source_fallback",
                                    f"条目处理失败（{type(exc).__name__}），可单独重试",
                                )
                    if not job.request.get('artwork'):
                        await reconcile_library(session, {row.root_id for row in selected})
                job.message = "任务完成，明确结果已自动应用，请查看待处理项"
                budget_fallbacks = (
                    await session.execute(
                        select(func.count())
                        .select_from(AgentResult)
                        .where(
                            AgentResult.job_id == job_id,
                            AgentResult.status == "budget_fallback",
                        )
                    )
                ).scalar_one()
                if budget_fallbacks:
                    job.message = f"任务完成；{budget_fallbacks} 项因预算限制转入常规流程，不代表资料无法识别"
                if runtime.model_pause:
                    job.message = f'任务已结束；{runtime.model_pause}，未核实的条目保留待处理'
                finished = await session.execute(
                    update(AgentJob)
                    .where(AgentJob.id == job_id, AgentJob.cancel_requested.is_(False))
                    .values(status="completed")
                )
                if not finished.rowcount:
                    raise AgentStopped()
        except (AgentStopped, TaskStopped):
            await session.rollback()
            await session.refresh(job)
            job.status = "cancelled"
            job.message = "任务已停止，已应用结果保留"
        except Exception as exc:
            await session.rollback()
            await session.refresh(job)
            job.status = "failed"
            job.message = str(exc) if isinstance(exc, SourceUnavailable) else f"任务失败（{type(exc).__name__}），已完成结果保留，可重试"
            logger.warning(
                "Agent job failed: job=%s reason=%s", job_id, type(exc).__name__
            )
        job.current_item = None
        job.finished_at = datetime.utcnow()
        elapsed_ms = int((time.monotonic() - started_at) * 1000)
        if job.kind == 'game':
            job.message += (f"；耗时 {elapsed_ms // 1000} 秒，模型请求 {job.calls} 次，资料复用 {counts['metadata_reused']} 款，"
                            f"平台重判 {counts['platform_rechecks']} 个版本，图片补查 {counts['artwork_rechecks']} 款，"
                            f"HTTP 400 冷却跳过 {counts['cooldowns']} 次")
        await session.commit()
        logger.info("Agent job finished: job=%s status=%s calls=%s tokens=%s", job_id, job.status, job.calls, job.tokens)
        if job.kind == 'game':
            logger.info('Game scan summary: job=%s duration_ms=%d calls=%d metadata_reused=%d '
                        'platform_rechecks=%d artwork_rechecks=%d http400_deferred=%d',
                        job_id, elapsed_ms, job.calls, counts['metadata_reused'],
                        counts['platform_rechecks'], counts['artwork_rechecks'], counts['cooldowns'])
        return job.status


def launch(job_id):
    task = asyncio.create_task(run_job(job_id))
    _tasks[job_id] = task
    task.add_done_callback(lambda _: _tasks.pop(job_id, None))


async def scheduled_scan(config):
    import time

    from services.patch_scan import run_patch_scan
    from services.root_scan import run_scan
    from services.scan_settings import mark_auto_scan

    async with database._session_factory() as session:
        settings, _ = await load_settings(session)
        if not settings.enabled:
            return await run_scan(config, update_last=True)
        if (
            settings.enabled
            and settings.model.strip()
            and settings.scheduled_game == "agent"
        ):
            active = (
                await session.execute(
                    select(AgentJob.id).where(
                        AgentJob.status.in_(["pending", "running"])
                    )
                )
            ).first()
            if active:
                return {"skipped": True}
            job = AgentJob(kind="game", request={'kind': 'game'}, status="pending")
            session.add(job)
            await session.commit()
            final = await run_job(job.id)
            mark_auto_scan(config, time.time())
            if final != 'completed':
                return {'status': final}
            result = {"agent": True}
        else:
            result = await run_scan(config, update_last=True)
        if result.get("skipped") or result.get('failed_roots') or result.get('status') in {'cancelled','failed'}:
            return result
        if (
            settings.enabled
            and settings.model.strip()
            and settings.scheduled_patch == "agent"
        ):
            job = AgentJob(kind="patch", request={'kind': 'patch'}, status="pending")
            session.add(job)
            await session.commit()
            await run_job(job.id)
        else:
            await run_patch_scan(mode="merge", session=session)
        return result
