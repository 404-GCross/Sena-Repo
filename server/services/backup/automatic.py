from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import secrets
import shutil
from contextlib import ExitStack
from datetime import datetime
from pathlib import Path
from typing import Any

from services.backup.common import SCOPE_ALL, SCOPE_PATCH, backup_dir, utc_timestamp
from services.backup.export import prepare_backup, write_backup
from utils.process_lock import process_lock, scan_lock_path

logger = logging.getLogger(__name__)


_auto_running = False


def auto_backup_running() -> bool:
    return _auto_running


def auto_backup_name(suffix: str, scope: str) -> str:
    return f"auto-sena-backup-{utc_timestamp()}-{scope}-{secrets.token_hex(3)}{suffix}"


def is_auto_backup(path: Path) -> bool:
    return (
        path.is_file()
        and path.name.startswith("auto-sena-backup-")
        and path.suffix.lower() in {".zip", ".json"}
    )


def list_auto_backups(config) -> list[Path]:
    root = backup_dir(config)
    if not root.is_dir():
        return []
    files = [path for path in root.iterdir() if is_auto_backup(path)]
    return sorted(files, key=lambda item: item.stat().st_mtime, reverse=True)


def prune_auto_backups(config, retention: dict[str, int], latest: Path) -> list[str]:
    """Grandfather-father-son cleanup; only files this feature created."""
    files = list_auto_backups(config)
    if not files:
        return []
    keep: set[Path] = {latest}
    last = int(retention.get("last") or 0)
    if last > 0:
        keep.update(files[:last])

    now = datetime.now()
    buckets = (
        (
            int(retention.get("daily") or 0),
            lambda stamp: stamp.strftime("%Y-%m-%d"),
            lambda stamp: (now.date() - stamp.date()).days,
        ),
        (
            int(retention.get("weekly") or 0),
            lambda stamp: stamp.strftime("%G-%V"),
            lambda stamp: max(0, (now.date() - stamp.date()).days) // 7,
        ),
        (
            int(retention.get("monthly") or 0),
            lambda stamp: stamp.strftime("%Y-%m"),
            lambda stamp: (now.year - stamp.year) * 12 + (now.month - stamp.month),
        ),
    )
    for limit, bucket_key, bucket_age in buckets:
        if limit <= 0:
            continue
        seen: set[str] = set()
        for path in files:
            stamp = datetime.fromtimestamp(path.stat().st_mtime)
            if bucket_age(stamp) >= limit:
                continue
            key = bucket_key(stamp)
            if key in seen:
                continue
            seen.add(key)
            keep.add(path)

    removed: list[str] = []
    for path in files:
        if path in keep:
            continue
        try:
            path.unlink()
            removed.append(path.name)
        except OSError as exc:
            logger.warning(
                "Auto backup cleanup failed: file=%s error=%s",
                path.name,
                type(exc).__name__,
            )
            continue
    return removed


def backup_fingerprint(payload: dict, include_media: bool) -> str:
    content = {key: value for key, value in payload.items() if key != "exported_at"}
    encoded = json.dumps([include_media, content], sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


async def run_auto_backup(config) -> dict[str, Any]:
    """Create one automatic backup, honouring the guards and retention policy."""
    global _auto_running
    from services import backup_schedule as sched

    settings = sched.load_backup_settings(config)
    started = datetime.now()
    lock_path = Path(config.data_path or "/data") / ".restore.lock"

    _auto_running = True
    try:
        with ExitStack() as stack:
            acquired = stack.enter_context(process_lock(lock_path, blocking=False))
            scan_idle = stack.enter_context(
                process_lock(scan_lock_path(config.data_path), blocking=False)
            )
            if not acquired or not scan_idle:
                sched.save_backup_settings(
                    config,
                    sched.record_skip(
                        settings, now=started, reason="busy", delay_minutes=5
                    ),
                )
                return {"skipped": "busy"}

            min_free = float(settings.get("min_free_gb") or 0)
            if min_free > 0:
                free = shutil.disk_usage(Path(config.data_path or "/data")).free
                if free < min_free * 1024 ** 3:
                    message = f"磁盘余量不足：{free / 1024 ** 3:.1f} GB"
                    sched.save_backup_settings(
                        config,
                        sched.record_failure(settings, now=started, message=message),
                    )
                    return {"skipped": "low-space", "error": message}

            scope = str(settings.get("scope") or SCOPE_ALL)
            include_media = bool(settings.get("include_media")) and scope != SCOPE_PATCH
            payload, media = await prepare_backup(config, scope, include_media)
            fingerprint = await asyncio.to_thread(backup_fingerprint, payload, include_media)
            root = backup_dir(config)
            settings = sched.load_backup_settings(config)
            previous = root / Path(settings.get("last_file") or "").name
            if (settings.get("skip_if_unchanged") and fingerprint == settings.get("last_fingerprint")
                    and is_auto_backup(previous)):
                sched.save_backup_settings(
                    config,
                    sched.record_skip(
                        settings,
                        now=started,
                        reason="unchanged",
                    ),
                )
                return {"skipped": "unchanged"}

            suffix = ".zip" if include_media else ".json"
            output = root / auto_backup_name(suffix, scope)
            await asyncio.to_thread(
                write_backup, output, payload, media, include_media=include_media
            )
            saved = sched.save_backup_settings(
                config,
                sched.record_success(
                    sched.load_backup_settings(config),
                    now=started,
                    file_name=output.name,
                    fingerprint=fingerprint,
                ),
            )
            removed = await asyncio.to_thread(
                prune_auto_backups, config, saved["retention"], output
            )
            return {
                "file": output.name,
                "bytes": output.stat().st_size,
                "removed": removed,
                "games": len(payload["library"].get("games") or []),
            }
    finally:
        _auto_running = False
