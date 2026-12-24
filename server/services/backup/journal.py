from __future__ import annotations

import json
import logging
import os
import secrets
import shutil
import sqlite3
from pathlib import Path

from services.backup.common import backup_dir, staged_backup, utc_iso, utc_timestamp
from utils.operation_error import fail

logger = logging.getLogger(__name__)


def database_path(config) -> Path:
    url = config.database_url
    marker = "sqlite+aiosqlite:///"
    if not url.startswith(marker):
        fail("当前数据库不是 SQLite，无法创建恢复快照", 4)
    return Path(url[len(marker):])


def snapshot_database(config, target: Path) -> None:
    source = sqlite3.connect(str(database_path(config)))
    try:
        with staged_backup(target) as tmp:
            destination = sqlite3.connect(str(tmp))
            try:
                source.backup(destination)
            finally:
                destination.close()
    finally:
        source.close()


def _restore_database(config, snapshot: Path) -> None:
    """Write the snapshot back through SQLite so live connections see the old data."""
    source = sqlite3.connect(str(snapshot))
    try:
        destination = sqlite3.connect(str(database_path(config)))
        try:
            source.backup(destination)
        finally:
            destination.close()
    finally:
        source.close()


def _write_text_atomic(path: Path, text: str, *, preserve_mode: bool = False) -> None:
    with staged_backup(path) as tmp:
        tmp.write_text(text, encoding="utf-8")
        if preserve_mode and path.is_file():
            shutil.copymode(path, tmp)


class _RestoreJournal:
    """Tracks everything a restore touches so a failure can be undone."""

    def __init__(self, config, snapshot: Path, journal_path: Path):
        self.config = config
        self.snapshot = snapshot
        self.journal_path = journal_path
        self.backups: dict[str, Path] = {}
        self.original_stats: dict[str, os.stat_result] = {}
        self.missing: list[Path] = []
        self.created_media: list[Path] = []

    @classmethod
    def begin(cls, config) -> "_RestoreJournal":
        safety = backup_dir(config)
        stamp = f"{utc_timestamp()}-{secrets.token_hex(3)}"
        snapshot = safety / f"db-before-restore-{stamp}.sqlite3"
        journal_path = safety / "restore-in-progress.json"
        if journal_path.is_file():
            logger.warning(
                "警告: 上一次恢复没有正常结束，安全快照保留在 "
                f"{safety}；如需回退请手动处理"
            )
        snapshot_database(config, snapshot)
        journal = cls(config, snapshot, journal_path)
        journal.write()
        return journal

    def record_file(self, path: Path) -> None:
        if path in self.created_media:
            return
        if path.is_file():
            copy = self.snapshot.with_name(f"{self.snapshot.stem}-{path.name}")
            original_stat = path.stat()
            with staged_backup(copy) as tmp:
                shutil.copyfile(path, tmp)
            self.backups[str(path)] = copy
            self.original_stats[str(path)] = original_stat
        else:
            self.missing.append(path)
        self.write()

    def record_media(self, path: Path) -> None:
        self.created_media.append(path)
        self.write()

    def write(self) -> None:
        payload = {
            "started_at": utc_iso(),
            "snapshot": str(self.snapshot),
            "files": {key: str(value) for key, value in self.backups.items()},
            "missing": [str(path) for path in self.missing],
            "created_media": [str(path) for path in self.created_media],
        }
        try:
            _write_text_atomic(
                self.journal_path,
                json.dumps(payload, ensure_ascii=False, indent=2),
            )
        except OSError as exc:
            logger.warning(
                "Restore journal write failed: file=%s error=%s",
                self.journal_path.name,
                type(exc).__name__,
            )

    def rollback(self, *, restore_database: bool = True) -> list[str]:
        lines: list[str] = []
        for path in self.created_media:
            try:
                path.unlink(missing_ok=True)
            except OSError:
                lines.append(f"无法删除恢复时写入的图片: {path}")
        for key, copy in self.backups.items():
            try:
                with staged_backup(Path(key)) as tmp:
                    shutil.copyfile(copy, tmp)
                    original = self.original_stats[key]
                    os.utime(tmp, ns=(original.st_atime_ns, original.st_mtime_ns))
                    tmp.chmod(original.st_mode & 0o777)
            except OSError:
                lines.append(f"无法还原文件: {key}")
        for path in self.missing:
            try:
                path.unlink(missing_ok=True)
            except OSError:
                lines.append(f"无法移除恢复时新建的文件: {path}")
        if restore_database:
            try:
                _restore_database(self.config, self.snapshot)
                lines.append("数据库已回滚到恢复前状态")
            except Exception as exc:  # noqa: BLE001 - report the snapshot instead of masking
                lines.append(
                    f"数据库自动回滚失败（{type(exc).__name__}），"
                    f"请用 {self.snapshot} 恢复"
                )
        return lines

    def finish(self) -> None:
        try:
            self.journal_path.unlink(missing_ok=True)
        except OSError:
            pass
