from __future__ import annotations

import asyncio
import logging
import threading
import time
from copy import deepcopy
from pathlib import Path

from config import load_config
from fastapi import HTTPException
from models.file_source import FileSource
from services.file_source import (
    SourceUnavailable,
    adapter_from_source,
)
from services.patch_records import (
    get_patch_index_dir,
    get_patches_dir,
    make_patch_id,
    merge_metadata_reset,
    nextmoe_mode_enabled,
    normalize_analysis_mode,
    normalize_patch_records,
    patch_in_root,
    patch_roots,
)
from services.task_stop import TaskStopped, checkpoint, run_id, stop_scope
from sqlalchemy import select
from utils.log_redaction import redact_exception

logger = logging.getLogger(__name__)


patch_scan_state: dict = {
    "status": "idle",
    "processed": 0,
    "total": 0,
    "current": "",
    "stage": "",
    "scanned": 0,
    "error": "",
    "started_at": 0.0,
    "finished_at": 0.0,
}
patch_scan_state_lock = threading.Lock()


def set_patch_scan_state(**values) -> None:
    with patch_scan_state_lock:
        patch_scan_state.update(values)


async def run_patch_scan(mode, session, confirm_empty_root=None, after_run=None):
    from utils.process_lock import process_lock, scan_lock_path
    with process_lock(scan_lock_path(load_config().data_path), blocking=False) as acquired:
        if not acquired:
            raise HTTPException(status_code=409, detail="扫描或恢复正在运行，请稍后重试")
        if confirm_empty_root is not None and (
            not after_run
            or after_run != patch_scan_state.get("run_id")
            or confirm_empty_root != patch_scan_state.get("empty_root")
        ):
            raise HTTPException(409, '确认已过期，请重新扫描补丁')
        return await patch_operation(
            "扫描补丁", lambda: _scan_patches_locked(mode, session, confirm_empty_root)
        )


async def patch_operation(label, work, request_key=None):
    key = run_id()
    with patch_scan_state_lock:
        if patch_scan_state.get("status") in {"running", "stopping"}:
            raise HTTPException(409, "已有补丁任务正在运行")
        patch_scan_state.update(
            run_id=key,
            request_key=request_key,
            operation=label,
            status="running",
            processed=0,
            total=0,
            current="",
            stage=label,
            scanned=0,
            error="",
            empty_root=None,
            started_at=time.time(),
            finished_at=0,
        )
    with stop_scope(key):
        try:
            result = await work()
            set_patch_scan_state(
                status="completed", stage="完成", finished_at=time.time()
            )
            return result
        except TaskStopped:
            set_patch_scan_state(
                status="cancelled",
                stage="已停止",
                current="",
                error="",
                finished_at=time.time(),
            )
            return {
                "status": "cancelled",
                "run_id": key,
                "message": "任务已停止，原补丁索引已保留",
            }
        except BaseException:
            set_patch_scan_state(status="failed", finished_at=time.time())
            raise


async def _scan_patches_locked(mode, session, confirm_empty_root=None):
    """Re-scan all configured patch roots and regenerate patches.json.

    mode=merge keeps configured metadata for files that still exist;
    mode=metadata rebuilds metadata but keeps rules and locks;
    mode=reset rebuilds the index from disk only.
    """
    scan_mode = str(mode or "merge").strip().lower()
    if scan_mode not in {"merge", "metadata", "reset"}:
        raise HTTPException(status_code=400, detail="mode 只能是 merge、metadata 或 reset")
    config = load_config()
    patches_dir = get_patches_dir(config)
    index_dir = get_patch_index_dir(config)
    index_dir.mkdir(parents=True, exist_ok=True)

    def on_progress(index: int, total: int, name: str) -> None:
        checkpoint()
        set_patch_scan_state(processed=index, total=total, current=name)

    try:
        from services.patch_discovery import scan_patches_dir, scan_patches_source
        from services.patch_index import load_existing, merge, publish_scan_index

        json_path = index_dir / "patches.json"
        existing = load_existing(json_path)
        scanned = []
        roots = await patch_roots(session)
        all_roots = roots
        def owner(entry):
            matches = (r for r in all_roots if patch_in_root(entry, r, patches_dir))
            return max(matches, key=lambda r: len(Path(r.path).parts), default=None)

        if confirm_empty_root is not None:
            roots = [r for r in roots if r.id == confirm_empty_root]
            if not roots:
                raise SourceUnavailable("补丁目录配置已变化，索引未修改")
        empty_roots = []
        stage_suffix = "（含 NextMoe 补全）" if nextmoe_mode_enabled() else ""
        for root_index, root in enumerate(roots, start=1):
            checkpoint()
            analysis_mode = normalize_analysis_mode(
                getattr(root, "analysis_mode", None),
                root.source_type,
            )
            set_patch_scan_state(
                stage=f"扫描根目录 {root_index}/{len(roots)}{stage_suffix}",
                processed=0,
                total=0,
                current="",
            )
            if root.source_type == "openlist":
                result = await session.execute(select(FileSource).where(FileSource.id == root.source_id))
                source = result.scalar_one_or_none()
                adapter = adapter_from_source(source, "openlist")
                remote_scanned = await asyncio.to_thread(
                    scan_patches_source,
                    adapter,
                    root.path,
                    "openlist",
                    root.source_id,
                    analysis_mode,
                    on_progress,
                )
                scanned.extend(remote_scanned)
                if not remote_scanned:
                    empty_roots.append(root)
                continue

            root_path = Path(root.path)
            local_scanned = await asyncio.to_thread(
                scan_patches_dir, root_path, analysis_mode, on_progress
            )
            for item in local_scanned:
                item["source_type"] = "local"
                item["source_id"] = None
                item["analysis_mode"] = analysis_mode
                item["source_path"] = str(root_path / item["file"])
                if root_path.resolve() != patches_dir.resolve():
                    item["file"] = str(root_path / item["file"])
                item.pop("patch_id", None)
                item["patch_id"] = make_patch_id(item)
            scanned.extend(local_scanned)
            if not local_scanned:
                empty_roots.append(root)

        checkpoint()
        existing_list = deepcopy(existing["patches"]) if existing is not None else []
        if confirm_empty_root is not None:
            if scanned:
                raise SourceUnavailable("目录已恢复非空，未清理；请重新合并刷新")
            kept = [
                p for p in existing_list if owner(p) is not roots[0]
            ]
            publish_scan_index(json_path, {"patches": kept}, expected=existing)
            return {
                "status": "completed",
                "scanned": 0,
                "message": "已清理指定空目录的补丁索引",
            }
        for root in empty_roots:
            if any(owner(p) is root for p in existing_list):
                message = f"补丁目录 #{root.id} 此前有记录，本次为空；请先检查挂载，索引未修改"
                set_patch_scan_state(
                    empty_root=root.id, stage="扫描未完成", error=message
                )
                raise HTTPException(
                    409,
                    {
                        "code": "empty_patch_root",
                        "root_id": root.id,
                        "run_id": patch_scan_state["run_id"],
                        "message": message,
                    },
                )
        if existing_list and not scanned:
            raise SourceUnavailable("补丁清单意外为空，索引未修改")
        if empty_roots and any(owner(p) is None for p in existing_list):
            raise SourceUnavailable('有空目录且部分旧补丁来源无法核实，索引未修改')
        if scan_mode == 'reset':
            existing_list = []
        if scan_mode == "metadata":
            merged_patches = normalize_patch_records(
                merge_metadata_reset(existing_list, scanned)
            )
        else:
            merged_patches = normalize_patch_records(merge(existing_list, scanned))
        checkpoint()
        publish_scan_index(json_path, {'patches': merged_patches}, expected=existing)
        logger.info(
            "Patch scan finished: roots=%d scanned=%d indexed=%d index=%s",
            len(roots),
            len(scanned),
            len(merged_patches),
            json_path,
        )
        set_patch_scan_state(
            status="completed",
            stage="完成",
            current="",
            scanned=len(scanned),
            finished_at=time.time(),
        )
        return {"message": "扫描完成", "scanned": len(scanned), "directory": str(index_dir)}
    except HTTPException:
        raise
    except TaskStopped:
        raise
    except SourceUnavailable as exc:
        set_patch_scan_state(
            status="failed", stage="扫描未完成", error=str(exc), finished_at=time.time()
        )
        raise HTTPException(409, str(exc)) from None
    except asyncio.CancelledError:
        logger.warning("Patch scan cancelled")
        set_patch_scan_state(
            status="failed",
            stage="已取消",
            error="任务被取消",
            finished_at=time.time(),
        )
        raise
    except Exception as e:
        logger.error("Patch scan failed: %s", redact_exception(e))
        set_patch_scan_state(
            status="failed",
            stage="失败",
            error=redact_exception(e),
            finished_at=time.time(),
        )
        raise HTTPException(
            status_code=500, detail="Patch scan failed; check server logs"
        )
