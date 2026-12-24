from __future__ import annotations

import asyncio
import logging
import time

from fastapi import HTTPException
from models.root_directory import RootDirectory
from services.file_source import (
    SourceUnavailable,
)
from services.importer import (
    UnexpectedEmptyRoot,
    clear_scanned_games,
    import_from_root,
    verified_snapshots,
)
from services.task_stop import TaskStopped, checkpoint, run_id, stop_scope
from utils.log_redaction import redact_exception
from utils.process_lock import process_lock, scan_lock_path

logger = logging.getLogger(__name__)


_scan_lock = asyncio.Lock()
scan_state = {
    "status": "idle",
    "roots_total": 0,
    "roots_completed": 0,
    "current_root": None,
    "started_at": None,
    "finished_at": None,
    "message": None,
}


def set_scan_state(**updates):
    if updates.get("status") == "pending":
        if scan_active():
            raise HTTPException(409, "已有扫描任务")
        updates['run_id'] = run_id()
        updates['empty_roots'] = []
    scan_state.update(updates)


def scan_active() -> bool:
    """Return whether a scan is queued or currently holding the scan lock."""
    return scan_state["status"] in {"pending", "running", "stopping"} or _scan_lock.locked()


async def run_scan(
    config, root_ids: list[int] | None = None, update_last: bool = False, key=None, **options
):
    if key is None:
        if scan_active():
            return {"skipped": True}
        set_scan_state(
            status="pending",
            started_at=time.time(),
            finished_at=None,
            current_root=None,
            roots_total=0,
            roots_completed=0,
            message=None,
        )
        key = scan_state["run_id"]
    with stop_scope(key):
        try:
            if scan_state["status"] == "stopping":
                raise TaskStopped()
            result = await _run_root_worker(config, root_ids, update_last, **options)
            if result.get("skipped"):
                set_scan_state(
                    status="failed",
                    finished_at=time.time(),
                    message="其他扫描或恢复任务正在运行，本次扫描未启动",
                )
            return result
        except SourceUnavailable as exc:
            set_scan_state(
                status="failed",
                current_root=None,
                finished_at=time.time(),
                message=str(exc),
                empty_roots=[exc.root_id]
                if isinstance(exc, UnexpectedEmptyRoot)
                else [],
            )
            return {"status": "failed", "run_id": key}
        except TaskStopped:
            set_scan_state(
                status="cancelled",
                current_root=None,
                finished_at=time.time(),
                message="任务已停止，已完成目录的结果保留",
            )
            if update_last:
                from services.scan_settings import mark_auto_scan

                mark_auto_scan(config, time.time())
            return {"status": "cancelled", "run_id": key}
        except BaseException:
            set_scan_state(
                status="failed",
                current_root=None,
                finished_at=time.time(),
                message="扫描未完成",
            )
            raise


async def _run_root_worker(config, root_ids, update_last, *, clear_existing=False, confirmed_empty_root=None):
    """Internal helper for auto-scan. Runs refresh-all without HTTP."""
    if _scan_lock.locked():
        return {"skipped": True, "reason": "scan already running"}
    import database
    from services.scan_settings import load_scan_settings, mark_auto_scan
    from sqlalchemy import select
    load_scan_settings(config)
    total_games = 0
    with process_lock(scan_lock_path(config.data_path), blocking=False) as locked:
        if not locked:
            return {"skipped": True, "reason": "scan already running"}
        async with _scan_lock:
            async with database._session_factory() as session:
                query = select(RootDirectory)
                if root_ids is not None:
                    query = query.where(RootDirectory.id.in_(root_ids))
                result = await session.execute(query)
                roots = result.scalars().all()
                checkpoint()
                set_scan_state(
                    status="running",
                    roots_total=len(roots),
                    roots_completed=0,
                    current_root=None,
                    started_at=time.time(),
                    finished_at=None,
                    message=None,
                )
                failed_roots: list[int] = []
                empty_roots = []
                if clear_existing and set(root_ids) != {r.id for r in roots}:
                    raise SourceUnavailable("根目录配置已变化，未执行清理")
                snapshots = (
                    await verified_snapshots(roots, config, session)
                    if clear_existing
                    else {}
                )
                targets = [(r.id, r.source_path or r.path) for r in roots]
                for root_id, path in targets:
                    checkpoint()
                    set_scan_state(
                        current_root=path,
                        roots_completed=scan_state["roots_completed"],
                    )
                    try:
                        if clear_existing:
                            await clear_scanned_games(session, [root_id])
                        stats = await import_from_root(
                            root_id,
                            config,
                            session,
                            scan_override=snapshots.get(root_id),
                            preserve_unseen=clear_existing,
                            confirm_empty=root_id == confirmed_empty_root,
                        )
                        total_games += stats.get("total_games", 0)
                    except Exception as exc:
                        await session.rollback()
                        logger.error(
                            "Scan root %s failed: %s",
                            root_id,
                            redact_exception(exc),
                        )
                        failed_roots.append(root_id)
                        if isinstance(exc, UnexpectedEmptyRoot):
                            empty_roots.append(root_id)
                    set_scan_state(roots_completed=scan_state['roots_completed'] + 1)
            checkpoint()
            if update_last:
                try:
                    mark_auto_scan(config, time.time())
                except Exception as exc:
                    logger.error(
                        "Failed to persist last auto-scan time: %s",
                        redact_exception(exc),
                    )
            if failed_roots:
                set_scan_state(
                    status="failed",
                    current_root=None,
                    finished_at=time.time(),
                    empty_roots=empty_roots,
                    message=(
                        f"目录 {failed_roots} 的枚举或入库未完成，旧条目已保留；请检查挂载、网盘分页和访问权限"
                    ),
                )
                return {
                    "status": "failed",
                    "total_games": total_games,
                    "roots_scanned": len(roots),
                    "failed_roots": failed_roots,
                }
            set_scan_state(
                status="completed",
                current_root=None,
                finished_at=time.time(),
                message=f"扫描完成，共处理 {len(roots)} 个目录",
            )
            return {"total_games": total_games, "roots_scanned": len(roots)}
