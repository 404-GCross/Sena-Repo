import asyncio
import sqlite3
import tempfile
import zipfile
from collections import Counter
from pathlib import Path

import database
from cli.common import audit, echo, fail, load_environment_file
from config import load_config
from models.agent import AgentJob
from models.scrape_job import ACTIVE_SCRAPE, ScrapeJob
from services.backup import common, journal
from services.library_repair import apply_plan, preview_id, repair_plan
from sqlalchemy import select, text
from utils.process_lock import process_lock, scan_lock_path


def repair_snapshot(config, media):
    directory = common.private_directory(common.backups_root(config) / 'library-repair')
    target = directory / common.backup_file_name('.zip', 'pre-repair')
    # A portable library export omits historical job IDs and model request records.
    with common.staged_backup(target) as staged, tempfile.TemporaryDirectory(dir=directory) as work:
        snapshot = Path(work) / 'sena_repo.db'
        journal.snapshot_database(config, snapshot)
        with zipfile.ZipFile(staged, 'w') as archive:
            archive.write(snapshot, snapshot.name)
            for kind, name in sorted(media):
                path = Path(config.data_path) / kind / name
                if path.is_symlink() or not path.is_file():
                    fail('相关图片缺失或不是常规文件，未执行修复')
                archive.write(path, f'{kind}/{name}')
        with zipfile.ZipFile(staged) as archive:
            if archive.testzip() is not None:
                fail('修复前备份校验失败，未执行修复')
    return target


async def cmd_repair(args):
    load_environment_file()
    config = load_config()
    if not journal.database_path(config).is_file():
        fail('未找到服务端数据库，请先检查数据目录')
    database.init_database(config)
    with process_lock(scan_lock_path(config.data_path), blocking=False) as idle:
        if not idle:
            fail('正在扫描或恢复，请稍后重试')
        async with database._session_factory() as session:
            await session.execute(text('BEGIN IMMEDIATE' if args.apply else 'BEGIN'))
            if args.apply and (await session.scalar(select(AgentJob.id).where(AgentJob.status.in_(['pending', 'running'])).limit(1))
                               or await session.scalar(select(ScrapeJob.id).where(ScrapeJob.status.in_(ACTIVE_SCRAPE)).limit(1))):
                fail('存在进行中的任务，请稍后重试')
            plan = await repair_plan(session)
            stamp = preview_id(plan)
            total = sum(p.safe for p in plan)
            for item in plan:
                owners = ', '.join(f'#{g.id}' for g in item.owners)
                echo(f'#{item.row.id} → {owners}  {item.reason or "可合并"}')
            echo(f'可合并 {total} 项，保留待确认 {len(plan) - total} 项')
            for reason, count in Counter(p.reason for p in plan if not p.safe).items():
                echo(f'  {reason}：{count}')
            if not args.apply:
                if total:
                    echo(f'仅预览，确认后执行 senacli repair-library --apply {stamp}')
                return 0
            if args.apply != stamp or not total:
                fail('预览已变化或没有可合并项，请重新预览')
            media = {(kind, Path(value).name) for p in plan if p.safe for game in [p.row, *p.owners]
                     for kind, value in [('covers', game.cover_path), ('backgrounds', game.bg_path)]
                     if value and not value.startswith(('http://', 'https://'))}
            try:
                archive = await asyncio.to_thread(repair_snapshot, config, media)
            except (OSError, sqlite3.Error, zipfile.BadZipFile) as exc:
                fail(f'修复前备份失败（{type(exc).__name__}），未执行修复')
            echo(f'已校验修复前快照：{archive}')
            await apply_plan(session, plan)
            await session.commit()
            audit('library.repaired', merged=total, retained=len(plan) - total)
            echo(f'已合并 {total} 项')
            return 0
