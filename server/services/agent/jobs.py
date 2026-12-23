from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import posixpath
import threading
import time
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path

import httpx
from pydantic import BaseModel, Field
from sqlalchemy import func, select, update
from sqlalchemy.orm import selectinload

import database
from config import load_config, reload_persisted_scraper_config
from models.agent import AgentJob, AgentResult
from models.file_source import FileSource
from models.game import Game, GameVersion, PlatformCategory
from models.root_directory import RootDirectory
from services.agent.inventory import game_discovery_files, inventory, inspect_file, relative_path
from services.agent.game_scan import GameScanState, ModelAttempts, ModelCooldown, RECHECK_SECONDS
from services.agent.metadata import Catalog, SelectionError, select_metadata, _anchor_matches, anchor_conflict_reason
from services.library_identity import ID_FIELDS, matches_source_titles, reconcile_library
from services.agent.covers import COVER_POLICY_VERSION, LEGACY_IMAGE_POLICY
from services.agent.nsfw import inspect_game_images
from services.agent.providers import ModelError, tool_spec
from services.agent.runtime import (
    AgentBudget,
    AgentConfigurationChanged,
    AgentStopped,
    Runtime,
    object_schema,
)
from services.agent.settings import load_settings
from services.task_stop import TaskStopped, stop_scope
from services.file_source import SourceUnavailable, canonical_source_path, adapter_from_source
from services.importer import (
    clear_scanned_games,
    guard_empty_root,
    import_from_root,
    read_root_snapshot,
    scanner_ignore_paths,
)
from services.scanner import (
    ArchiveFile,
    CompanyFolder,
    GameFolder,
    get_ignore_paths,
    scan_root,
    scan_source,
)
from services.agent.backgrounds import AgentBackgroundPolicy
from services.scraper.orchestrator import _apply_result, scrape_single_game
from utils.process_lock import process_lock, scan_lock_path
from utils.log_redaction import redact_text

logger = logging.getLogger(__name__)
_tasks: dict[int, asyncio.Task] = {}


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


class Group(BaseModel):
    candidate: int = Field(ge=0)
    files: list[int] = Field(min_length=1, max_length=100)
    evidence: str = Field(min_length=1, max_length=2000)


class Discovery(BaseModel):
    groups: list[Group] = Field(default_factory=list, max_length=40)


class PatchSelection(BaseModel):
    candidate: int = Field(ge=0)
    patch_dir: str = Field(default="", max_length=512)
    target_dir: str = Field(default="", max_length=512)
    copy_only: bool = False
    instruction_quote: str = Field(default="", max_length=1000)
    evidence: str = Field(min_length=1, max_length=2000)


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


def discovery_batches(files):
    batches = defaultdict(list)
    for item in files:
        batches[posixpath.dirname(item['relative'])].append(item)
    for parent, siblings in batches.items():
        # Tool IDs are local to one prompt, not the traversal order of the entire library.
        siblings.sort(key=lambda entry: entry['relative'])
        yield parent, [dict(entry, id=index) for index, entry in enumerate(siblings)]


def discovery_digest(root, source_path, snapshot, settings, scrapers):
    inputs = settings.model_dump(include={'provider', 'protocol', 'base_url', 'model', 'preferences', 'vision',
                                          'remote_archive_mb', 'rounds'})
    return hashlib.sha256(json.dumps([
        'directory-v2', root.id, root.source_type, root.source_id, source_path,
        [[item[k] for k in ('relative', 'size', 'modified', 'archive')] for item in snapshot],
        inputs, [s.source_name for s in scrapers],
    ], sort_keys=True, ensure_ascii=False).encode()).hexdigest()


async def discover_root(runtime, root, preflight=None):
    session, config = runtime.session, load_config()
    source = await session.get(FileSource, root.source_id) if root.source_id else None
    ignored = await get_ignore_paths(session)
    source_path = root.source_path or root.path
    assigned, groups, existing = set(), [], {}
    identity_groups = {}
    known_identities = {}
    id_fields = {
        "steam": "steam_id",
        "vndb_kana": "vndb_id",
        "bangumi": "bangumi_id",
        "hikarinagi": "hikarinagi_id",
        "nextmoe": "nextmoe_id",
    }
    for saved in (
        await session.execute(
            select(Game).where(Game.root_id == root.id, Game.is_deleted.is_(False), Game.versions.any())
        )
    ).scalars():
        for provider, field in id_fields.items():
            if getattr(saved, field):
                identity = (provider, str(getattr(saved, field)))
                known_identities[identity] = (
                    saved.id if identity not in known_identities else None
                )
    known = (
        (
            await session.execute(
                select(GameVersion).join(Game).where(Game.root_id == root.id)
            )
        )
        .scalars()
        .all()
    )
    for version in known:
        existing[version.source_path or version.file_path] = version.game_id
    loose_paths = set(await session.scalars(select(Game.folder_path).where(
        Game.root_id == root.id, Game.is_deleted.is_(False), ~Game.versions.any())))
    catalog = Catalog(config, runtime.job.actor_id, runtime)
    inventory_complete = True
    try:
        try:
            files = preflight[0] if preflight is not None else await collect_inventory(runtime, root, source, ignored)
        except AgentStopped:
            raise
        except Exception:
            inventory_complete = False
            files = []
            await record(
                runtime, root.id, "", "fallback", "目录无法进行智能分析，使用常规扫描"
            )
        candidates = game_discovery_files(files)
        if len(candidates) != len(files):
            logger.info('Agent discovery skipped nested EXE backups: job=%s root=%s count=%d',
                        runtime.job.id, root.id, len(files) - len(candidates))
        for parent, siblings in discovery_batches(candidates):
            if not any(
                f["archive"] or f["relative"].lower().endswith(".exe") for f in siblings
            ):
                continue
            for start in range(0, len(siblings), 40):
                await runtime.check()
                batch = siblings[start : start + 40]
                snapshot = [
                    {k: f[k] for k in ("id", "relative", "size", "modified", "archive")}
                    for f in batch
                ]
                digest = discovery_digest(root, source_path, snapshot, runtime.settings, catalog.scrapers)
                old = (
                    await session.execute(
                        select(AgentResult)
                        .where(
                            AgentResult.fingerprint == digest,
                            AgentResult.status == "identified",
                        )
                        .order_by(AgentResult.id.desc())
                        .limit(1)
                    )
                ).scalar_one_or_none()
                if old is not None and not runtime.job.request.get("retry"):
                    batch_archives = [f for f in batch if f["archive"]]
                    executables = [f for f in batch if f['relative'].lower().endswith('.exe')]
                    if (batch_archives or executables) and all(f['path'] in existing for f in batch_archives) and all(
                        canonical_source_path(root.source_type, root.source_id, posixpath.dirname(f['path'])) in loose_paths
                        for f in executables
                    ):
                        assigned.update(f["path"] for f in batch_archives)
                        assigned.update(f['path'] for f in executables)
                        await record(
                            runtime,
                            parent or str(root.id),
                            digest,
                            "cached",
                            "复用未变化目录的现有归组",
                        )
                        continue
                tools = catalog.tools()
                tools["inspect_file"] = (
                    tool_spec(
                        "inspect_file",
                        "Read archive listing or bounded instructions from this inventory",
                        object_schema({"file": {"type": "integer"}}),
                    ),
                    lambda args, batch=batch: inspect_tool(
                        root, source, batch, runtime.settings, args
                    ),
                )
                previous = await session.scalar(select(AgentResult.data).where(
                    AgentResult.fingerprint == digest, AgentResult.data['item_kind'].as_string() == 'directory'
                ).order_by(AgentResult.id.desc()).limit(1))
                failures = dict((previous or {}).get('bad_requests', {}))
                runtime.model_attempts = ModelAttempts(runtime, failures, digest)
                try:
                    data = await runtime.reason(
                        "discovery",
                        {
                            "files": snapshot,
                            "sources": [s.source_name for s in catalog.scrapers],
                        },
                        Discovery.model_json_schema(),
                        tools,
                    )
                    proposals = Discovery.model_validate(data).groups
                    accepted = []
                    for proposal in proposals:
                        if proposal.candidate >= len(catalog.results):
                            continue
                        selected = [f for f in batch if f["id"] in proposal.files]
                        if len(selected) != len(set(proposal.files)) or any(
                            f["path"] in assigned for f in selected
                        ):
                            continue
                        owners = {
                            existing[f["path"]]
                            for f in selected
                            if f["path"] in existing
                        }
                        if len(owners) > 1:
                            await record(
                                runtime,
                                parent,
                                digest,
                                "review",
                                "文件已属于多个游戏，保留原归组",
                            )
                            continue
                        result = catalog.results[proposal.candidate]
                        identity = (result.source_name, result.source_id)
                        new_archives = [f for f in selected if f['archive'] and f['path'] not in existing]
                        if new_archives and (owners or known_identities.get(identity) or identity in identity_groups):
                            if not matches_source_titles(new_archives, result):
                                await record(runtime, parent, digest, 'review', '文件与目录名不能核实该作品版本，未自动并入已有游戏')
                                continue
                        if not owners and new_archives and known_identities.get(identity):
                            owners.add(known_identities[identity])
                        archives = [
                            ArchiveFile(Path(f["path"]).name, f["path"], f["size"], f['modified'])
                            for f in selected
                            if f["archive"]
                        ]
                        executables = [
                            f
                            for f in selected
                            if f["relative"].lower().endswith(".exe")
                        ]
                        if not archives and not executables:
                            continue
                        path = (
                            archives[0].filepath
                            if archives
                            else posixpath.dirname(executables[0]["path"])
                        )
                        if owners:
                            owner = await session.get(Game, next(iter(owners)))
                            if not all(_anchor_matches(result, {f: getattr(owner, f) for f in ID_FIELDS})):
                                assigned.update(f['path'] for f in selected if f['path'] in existing)
                                await record(runtime, parent, digest, 'review', '候选作品与文件已有的作品 ID 冲突，保留归属待核实')
                                continue
                            if (owner.metadata_locked or owner.name_locked or owner.nsfw_manual or owner.is_deleted or owner.entry_source != 'library'
                                    or (new_archives and owner.release_date and result.release_date and owner.release_date != result.release_date)):
                                assigned.update(f['path'] for f in selected if f['path'] in existing)
                                if new_archives:
                                    await record(runtime, parent, digest, 'review', '已有条目锁定或发行版本不符，新增文件交给常规扫描')
                                continue
                            path = owner.folder_path
                            prefix = f"openlist://{root.source_id or 0}"
                            if path.startswith(prefix + '/'):
                                path = path[len(prefix) :]
                        if not archives:
                            identity = ('directory', path)
                        if identity in identity_groups:
                            target = identity_groups[identity]
                            if owners and target.path != path:
                                await record(
                                    runtime,
                                    parent,
                                    digest,
                                    "review",
                                    "同一作品已有不同归组，保留管理员的现有记录",
                                )
                                continue
                            target.archives.extend(archives)
                        else:
                            target = GameFolder(result.title, path, archives, verified=True)
                            identity_groups[identity] = target
                            groups.append(
                                CompanyFolder(
                                    result.developer or "未知会社",
                                    source_path,
                                    [target],
                                )
                            )
                        assigned.update(f["path"] for f in selected)
                        accepted.append(
                            {
                                "name": result.title,
                                "source": result.source_name,
                                "source_id": result.source_id,
                                "evidence": proposal.evidence,
                                "directory_only": not archives,
                            }
                        )
                    remaining = sum(
                        (f["archive"] or f["relative"].lower().endswith(".exe"))
                        and f["path"] not in assigned
                        for f in batch
                    )
                    if accepted:
                        outcome = "partial" if remaining else "identified"
                        summary = f"已识别 {len(accepted)} 组游戏"
                        if remaining:
                            summary += f"；另有 {remaining} 个候选文件交给常规扫描"
                    else:
                        outcome = "unmatched" if remaining else "skipped"
                        summary = (
                            "未获得可验证的匹配，交给常规扫描"
                            if remaining
                            else "保留已有锁定或归组记录"
                        )
                    await record(
                        runtime,
                        parent or str(root.id),
                        digest,
                        outcome,
                        summary,
                        {"groups": accepted, "unresolved_files": remaining},
                    )
                except (ModelError, ValueError) as exc:
                    outcome, summary = fallback_details(exc)
                    await record(
                        runtime,
                        parent or str(root.id),
                        digest,
                        outcome,
                        summary,
                        {"bad_requests": failures},
                    )
                finally:
                    runtime.model_attempts = None
        await runtime.check()
        exclusions = (
            scanner_ignore_paths(root.source_type or "local", root.source_id, ignored)
            | assigned
        )
        structure, depth = (
            getattr(config, "_scan_structure", "company_game"),
            getattr(config, "_scan_depth", None),
        )
        if preflight is not None:
            regular = preflight[1]
            for company in regular.companies:
                for group in company.games:
                    group.archives = [
                        a for a in group.archives if a.filepath not in assigned
                    ]
        elif root.source_type == "openlist":
            regular = await asyncio.to_thread(
                scan_source,
                adapter_from_source(source, "openlist"),
                source_path,
                exclusions,
                structure,
                depth,
            )
        else:
            regular = await asyncio.to_thread(
                scan_root, source_path, exclusions, structure, depth
            )
        regular.companies = [
            CompanyFolder(c.name, c.path, [g for g in c.games if g.archives])
            for c in regular.companies
        ]
        accounted = assigned | {
            a.filepath for c in regular.companies for g in c.games for a in g.archives
        }
        unresolved = [
            f["relative"]
            for f in candidates
            if f["path"] not in accounted
            and (f["archive"] or f["relative"].lower().endswith(".exe"))
        ]
        if unresolved:
            await record(
                runtime,
                root.id,
                "",
                "review",
                f"{len(unresolved)} 个文件尚未识别，保留原文件待确认",
                {"files": unresolved[:200]},
            )
        regular.companies.extend(groups)
        await guard_empty_root(
            root.id,
            any(i["archive"] or i["path"].lower().endswith(".exe") for i in files)
            or any(c.games for c in regular.companies),
            session,
        )
        await import_from_root(
            root.id, config, session, scan_override=regular, preserve_unseen=True,
            inventory=files if inventory_complete else None,
        )
        return files
    finally:
        await catalog.close()


async def check_game_nsfw(runtime, game, client, config):
    result = await inspect_game_images(runtime, game, client, config)
    if result is not None:
        await record(
            runtime,
            game.id,
            result.fingerprint,
            result.status,
            result.summary,
            result.data,
        )
        logger.info(
            "Agent image NSFW check: job=%s game=%s status=%s",
            runtime.job.id,
            game.id,
            result.status,
        )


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


async def scrape_game(runtime, game, client):
    session, config = runtime.session, load_config()
    if game.metadata_locked:
        return
    versions = (await session.scalars(select(GameVersion).where(GameVersion.game_id == game.id)
                                      .order_by(GameVersion.id))).all()
    digest = legacy_game_digest(game, versions, runtime.settings)
    scan = None
    if runtime.job.kind == 'game':
        reload_persisted_scraper_config(config)
        scan = GameScanState(runtime, game, config, versions)
        await scan.load(digest)
        runtime.game_scan = scan
        runtime.model_attempts = ModelAttempts(runtime, scan.data.setdefault('bad_requests', {}), scan.key)
        if not hasattr(runtime, 'scan_counts'):
            runtime.scan_counts = Counter()
    try:
        await _scrape_game_stages(runtime, game, versions, client, config, digest, scan)
    finally:
        if scan is not None:
            runtime.game_scan = None
            runtime.model_attempts = None


async def _scrape_game_stages(runtime, game, versions, client, config, digest, scan):
    session = runtime.session
    if scan is None and (
        not (runtime.settings.portrait and not game.cover_path)
        and not any(v.platform_is_fallback for v in versions)
        and await cached(runtime, digest, game)
    ):
        await check_game_nsfw(runtime, game, client, config)
        await record(runtime, game.id, digest, "cached", "复用未变化条目的已应用结果")
        return
    platforms = set((await session.execute(select(PlatformCategory.name))).scalars())
    if scan:
        await session.refresh(game)
        if game.metadata_locked or game.is_deleted:
            await record(runtime, game.id, digest, 'skipped', '已锁定或已移除，保留原资料')
            return
        if runtime.job.request.get('artwork'):
            await _reuse_game(runtime, game, client, config, scan)
            return
        retry_text = scan.data.get('metadata_retry_at')
        # A missing cover cannot be retried by ID before the work is bound.
        missing_identity = not scan.image_reference('cover') and not any(getattr(game, field) for field in ID_FIELDS)
        if (not missing_identity and scan.data.get('metadata') == scan.metadata_key()
                and not (retry_text and (scan.forced or time.time() >= retry_text))):
            runtime.scan_counts['metadata_reused'] += 1
            await scan.platforms(platforms)
            await _reuse_game(runtime, game, client, config, scan)
            return
    catalog = Catalog(config, runtime.job.actor_id, runtime)
    try:
        try:
            result, evidence = await select_metadata(
                runtime,
                catalog,
                {
                    "game": game.name,
                    "replace_cover": not game.cover_path
                    or runtime.settings.update_mode == "overwrite",
                    "files": [
                        {
                            "id": v.id,
                            "filename": v.filename,
                            "platform": v.platform,
                            "platform_is_fallback": v.platform_is_fallback,
                        }
                        for v in versions
                    ][:100],
                    "allowed_platforms": [] if scan else sorted(platforms),
                    "saved_ids": {
                        k: getattr(game, k)
                        for k in (
                            "vndb_id",
                            "steam_id",
                            "bangumi_id",
                            "hikarinagi_id",
                            "nextmoe_id",
                        )
                    },
                },
            )
            original_updated = game.updated_at
            await session.refresh(game)
            saved_ids = {f: getattr(game, f) for f in ID_FIELDS}
            if not all(_anchor_matches(result, saved_ids)):
                await record(runtime, game.id, digest, 'review', anchor_conflict_reason(result, saved_ids))
                return
            if game.metadata_locked or game.updated_at != original_updated:
                await record(
                    runtime,
                    game.id,
                    digest,
                    "review",
                    "分析期间条目已修改，保留最新数据",
                )
                return
            await runtime.check()
            background_policy = AgentBackgroundPolicy(
                runtime.settings.background_preference, runtime.settings.update_mode == 'overwrite', result,
            )
            await background_policy.apply([result, *catalog.results], game, client, session, config)
            if game.metadata_locked:
                await record(runtime, game.id, digest, 'review', '条目已锁定，保留现有资料')
                return
            cover_saved = await _apply_result(
                result,
                result.source_name,
                game,
                client,
                config.covers_path,
                session,
                config,
                runtime.settings.update_mode,
                nsfw_enable_only=runtime.settings.image_nsfw,
                allow_cover=not runtime.settings.portrait
                or catalog.cover_data is not None,
                cover_data=catalog.cover_data,
                allow_background=False,
            )
            if not game.name_locked:
                game.name = result.title or game.name
            for version in ([] if scan else versions):
                await session.refresh(version)
                platform = catalog.selection.platforms.get(str(version.id))
                if platform in platforms and version.platform_is_fallback:
                    version.platform = platform
                    version.platform_is_fallback = False
            await session.commit()
            # Fill only missing fields so fallback cannot replace the selected cover.
            missing_metadata = (
                not game.description
                or not game.developer
                or (
                    not game.cover_path
                    and runtime.settings.cover_fallback == "original"
                )
            )
            needs_background = not game.bg_path or (background_policy.overwrite and not background_policy.saved)
            if missing_metadata or needs_background:
                await scrape_single_game(
                    game,
                    catalog.scrapers,
                    client,
                    config.covers_path,
                    session,
                    config,
                    "missing" if missing_metadata else "background",
                    allow_cover=not runtime.settings.portrait,
                    background_policy=background_policy,
                )
            await check_game_nsfw(runtime, game, client, config)
            if not scan:
                digest = legacy_game_digest(game, versions, runtime.settings)
            decision = catalog.cover_decision
            audit = {}
            if decision is not None:
                recommended = catalog.selection.cover
                if decision.asset is not None and not cover_saved:
                    catalog.cover_review = "已选定封面但未写入，保留现有封面待复核"
                saved = decision.selected if cover_saved else None
                reason = catalog.cover_review or decision.selection_reason
                audit["cover_decision"] = _cover_audit(runtime.job.id, game.id, result, decision, recommended, cover_saved, reason)
                outcome = f"实际写入 {decision.source} #{saved}" if saved is not None else "未写入"
                suggestion = f"#{recommended}" if recommended is not None else "无"
                evidence = f"封面：{result.source_name} 推荐 {suggestion}，{outcome}。{reason}。作品匹配依据：{evidence}"
            elif catalog.cover_review:
                evidence += '；' + catalog.cover_review
            background_failed = bool(background_policy.attempted) and not background_policy.saved
            if background_failed:
                evidence += '；背景候选均未写入，保留原背景，可重试'
            if scan:
                await scan.platforms(platforms)
                scan.data.update(metadata=scan.metadata_key(), source=result.source_name)
                scan.data['metadata_retry_at'] = 0 if game.description and game.developer else time.time() + RECHECK_SECONDS
                cover_pending = catalog.cover_review or ('' if scan.image_reference('cover') else '缺少封面，稍后补查')
                scan.complete_cover(catalog, cover_pending, write_failed=bool(decision and decision.asset and not cover_saved))
                scan.complete_background(background_policy, catalog)
            await record(
                runtime,
                game.id,
                digest,
                "partial" if catalog.cover_review or background_failed else "applied",
                evidence,
                {
                    "game_id": game.id,
                    "name": game.name,
                    "source": result.source_name,
                    "cover_checks": catalog.cover_checks,
                    "background_failed": background_failed,
                    **audit,
                },
            )
        except (ModelError, ValueError) as exc:
            outcome, summary = fallback_details(exc)
            if isinstance(exc, ModelCooldown):
                await scan.platforms(platforms)
                await check_game_nsfw(runtime, game, client, config)
                await record(runtime, game.id, digest, 'model_fallback', str(exc), {'retry_at': exc.until})
                return
            if runtime.settings.portrait:
                summary += "；封面需通过作品和构图校验，已保留现有封面"
            await runtime.check()
            fallback = await scrape_single_game(
                game,
                catalog.scrapers,
                client,
                config.covers_path,
                session,
                config,
                "missing",
                allow_cover=not runtime.settings.portrait,
                background_policy=AgentBackgroundPolicy(
                    runtime.settings.background_preference, runtime.settings.update_mode == 'overwrite',
                ),
            )
            await check_game_nsfw(runtime, game, client, config)
            if scan:
                await scan.platforms(platforms)
            await record(
                runtime,
                game.id,
                digest,
                outcome,
                summary,
                {"game_id": game.id, "fallback_completed": bool(fallback and game.cover_path and game.bg_path and game.description and game.developer)},
            )
    finally:
        await catalog.close()


def _cover_audit(job_id, game_id, work, decision, recommended, written, reason):
    saved = decision.selected if written else None
    preview = decision.asset.preview if written and decision.asset else None
    logger.info('Cover decision: job=%s game=%s source=%s work_id=%s selected=%s written=%s reason=%s',
                job_id, game_id, decision.source or work.source_name, decision.source_id or work.source_id,
                decision.selected, written, redact_text(reason, limit=400))
    return {
        'policy': COVER_POLICY_VERSION, 'source_id': work.source_id,
        'edition_title': decision.edition_title, 'bindings': decision.bindings,
        'selected_source': decision.source if decision.asset else None,
        'selected_source_id': decision.source_id if decision.asset else None,
        'orientation': ('landscape' if preview.width > preview.height else 'portrait') if preview else None,
        'language': next((r.get('language') for r in decision.checks if r.get('cover') == saved), None),
        'recommended': recommended, 'selected': decision.selected, 'saved': saved,
        'saved_sha256': preview.digest if preview else None, 'reason': reason,
    }


async def _reuse_game(runtime, game, client, config, scan):
    info = {'source': scan.data.get('source')}
    target = runtime.job.request.get('artwork')
    due = [target] if target else [kind for kind in ('cover', 'background') if scan.image_due(kind)]
    if target and scan.image_reference(target) and runtime.settings.update_mode != 'overwrite':
        scan.completed_image(target)
        await record(runtime, game.id, scan.key, 'cached', '图片已经存在，按仅补缺设置保留', info)
        return
    if due:
        runtime.scan_counts['artwork_rechecks'] += 1
        catalog = Catalog(config, runtime.job.actor_id, runtime)
        before = game.updated_at
        ids = {field: getattr(game, field) for field in ID_FIELDS}
        try:
            if not info['source']:
                info['source'] = next((s.source_name for s in catalog.scrapers if ids.get(
                    'vndb_id' if s.source_name == 'vndb_kana' else f'{s.source_name}_id')), None)
            if not info['source']:
                await record(runtime, game.id, scan.key, 'review', '缺少可用的作品绑定，请先核对资料来源', info)
                return
            work = await catalog.bound_artwork(info['source'], ids, cover_title=game.name if 'cover' in due and runtime.settings.portrait else None)
            if work is None:
                info['cover_checks'] = catalog.cover_checks
                if catalog.artwork_conflict:
                    for kind in due:
                        scan.completed_image(kind, catalog.artwork_conflict, review=True)
                    await record(runtime, game.id, scan.key, 'review', catalog.artwork_conflict, info)
                    return
                for kind in due:
                    scan.completed_image(kind, catalog.primary_lookup_issue or '已绑定的来源未返回可核实的作品图片', retry_soon=catalog.source_unavailable)
            else:
                decision = None
                if 'cover' in due and runtime.settings.portrait:
                    decision = await catalog.choose_cover(work, {'game': game.name, 'saved_ids': ids})
                    work.cover_url = decision.asset.url if decision.asset else ''
                    info['cover_checks'] = catalog.cover_checks
                await runtime.check()
                await runtime.session.refresh(game)
                if game.updated_at != before or game.metadata_locked or game.is_deleted:
                    await record(runtime, game.id, scan.key, 'review', '补查期间条目已变化，保留最新资料')
                    return
                if 'cover' in due:
                    saved = await _apply_result(work, work.source_name, game, client, config.covers_path,
                        runtime.session, config, 'images', allow_background=False,
                        allow_cover=bool(work.cover_url), cover_data=decision.asset.data if decision and decision.asset else None)
                    pending = '' if saved else (decision.reason if decision else '') or '未能写入已核实的封面'
                    scan.complete_cover(catalog, pending, write_failed=bool(work.cover_url) and not saved)
                    if decision:
                        info['cover_decision'] = _cover_audit(runtime.job.id, game.id, work, decision, catalog.selection.cover, saved, pending or decision.selection_reason)
                if 'background' in due:
                    policy = AgentBackgroundPolicy(runtime.settings.background_preference,
                        runtime.settings.update_mode == 'overwrite' or not scan.image_reference('background'), work)
                    await policy.apply([work], game, client, runtime.session, config)
                    if not policy.saved:
                        async for alternate in catalog.bound_cover_sources(work, ids, require_model=False):
                            await policy.apply([alternate], game, client, runtime.session, config)
                            if policy.saved:
                                break
                    scan.complete_background(policy, catalog)
                await runtime.session.commit()
        except (httpx.HTTPError, OSError, ValueError, asyncio.TimeoutError, ModelError) as exc:
            for kind in due:
                scan.completed_image(kind, f'图片补查未完成（{type(exc).__name__}）', retry_soon=True)
        finally:
            await catalog.close()
    pending = '；'.join(dict.fromkeys(stage['pending'] for k in ('cover', 'background')
                                   if (stage := scan.data.get(k, {})).get('pending')))
    if not target or scan.image_reference(target):
        await check_game_nsfw(runtime, game, client, config)
    await record(runtime, game.id, scan.key, 'partial' if pending else 'cached',
                 '复用已核验资料；' + (pending or '版本与图片检查完成'), info)


async def patch_scan(runtime):
    from api import steam_patch as api
    from scan_patches import (
        _enrich_identity,
        _guess_app_id,
        _guess_type,
        DEFAULT_TYPE_KEYWORDS,
    )

    session, config = runtime.session, load_config()
    index = api._get_patch_index_dir(config)
    index.mkdir(parents=True, exist_ok=True)
    roots = await api._patch_roots(session)
    current = api._load_all_patches(index)
    by_id = {api._make_patch_id(p): p for p in current}
    inventories = []
    for root in roots:
        await start_item(runtime, "directory", root.id, root.path)
        source = (
            await session.get(FileSource, root.source_id) if root.source_id else None
        )
        fallback = None
        try:
            files = await collect_inventory(runtime, root, source, set())
        except AgentStopped:
            raise
        except Exception:
            from scan_patches import scan_patches_dir, scan_patches_source

            try:
                if root.source_type == "openlist":
                    fallback = await asyncio.to_thread(
                        scan_patches_source,
                        adapter_from_source(source, "openlist"),
                        root.path,
                        "openlist",
                        root.source_id,
                        root.analysis_mode,
                    )
                else:
                    fallback = await asyncio.to_thread(
                        scan_patches_dir, Path(root.path), root.analysis_mode
                    )
                    for entry in fallback:
                        entry["source_path"] = str(Path(root.path) / entry["file"])
                        entry["file"] = entry["source_path"]
                        entry["source_type"] = "local"
                        entry["source_id"] = None
                files = []
            except AgentStopped:
                raise
            except Exception as exc:
                raise SourceUnavailable("补丁目录无法完整读取，原索引已保留") from exc
        if (
            not fallback
            and not any(i["archive"] for i in files)
            and any(
                api._patch_in_root(p, root, api._get_patches_dir(config))
                for p in current
            )
        ):
            raise SourceUnavailable(f"补丁目录 #{root.id} 意外为空，原索引已保留")
        inventories.append((root, source, files, fallback))
    selected_keys = set(runtime.job.request.get("patch_keys") or [])
    plan = {}
    for root, _, files, fallback in inventories:
        for entry in fallback or []:
            entry.pop("patch_id", None)
            key = api._make_patch_id(entry)
            if not selected_keys or key in selected_keys:
                plan[key] = Path(entry.get("display_file") or entry["file"]).name
        for item in files:
            if item["archive"]:
                key = api._make_patch_id({"source_type": root.source_type, "source_id": root.source_id, "source_path": item["path"]})
                if not selected_keys or key in selected_keys:
                    plan[key] = Path(item["relative"]).name
    runtime.job.item_plan = plan
    runtime.job.current_item = None
    await session.commit()
    session.expire(runtime.job, ["item_plan"])
    for root, source, files, fallback in inventories:
        await runtime.check()
        if fallback is not None:
            await start_item(runtime, "directory", root.id, root.path)
            from scan_patches import load_existing, publish_scan_index
            path = index / "patches.json"
            snapshot = load_existing(path)
            latest = {api._make_patch_id(p): p for p in (snapshot or {}).get("patches", [])}
            fallback_keys = []
            for entry in fallback:
                key = api._make_patch_id(entry)
                if selected_keys and key not in selected_keys:
                    continue
                old = latest.get(key, {})
                fallback_keys.append(key)
                if not old.get("locked") and not old.get("metadata_locked"):
                    latest[key] = {
                        **entry,
                        **{k: v for k, v in old.items() if v not in (None, "")},
                        "size": entry.get("size", 0),
                    }
            if fallback_keys:
                publish_scan_index(path, {"patches": list(latest.values())}, expected=snapshot)
            await record(runtime, root.id, '', 'fallback', '智能清单不可用，该目录已使用常规补丁扫描', {"fallback_completed": True})
            for key in fallback_keys:
                await runtime.check()
                await start_item(runtime, "patch", key, plan[key])
                result = latest[key]
                if result.get("locked") or result.get("metadata_locked"):
                    await record(runtime, key, "", "skipped", "补丁已锁定，保留原配置")
                else:
                    confirmed = result.get("manifest_status") == "confirmed"
                    await record(runtime, key, "", "applied" if confirmed else "review",
                                 "常规扫描已完成" if confirmed else "补丁已识别，安装配置待确认", {"patch": result})
            continue
        for item in files:
            if not item["archive"]:
                continue
            await runtime.check()
            record_data = {
                "file": canonical_source_path(
                    root.source_type, root.source_id, item["path"]
                ),
                "source_path": item["path"],
                "source_type": root.source_type,
                "source_id": root.source_id,
                "display_file": item["relative"],
                "size": item["size"],
                "analysis_mode": root.analysis_mode or "auto",
            }
            key = api._make_patch_id(record_data)
            if selected_keys and key not in selected_keys:
                continue
            previous = dict(by_id.get(key) or {})
            await start_item(runtime, "patch", key, plan[key])
            if previous.get("locked") or previous.get("metadata_locked"):
                await record(runtime, key, "", "skipped", "补丁已锁定，保留原配置")
                continue
            digest = fingerprint(
                [
                    root.id,
                    item["relative"],
                    item["size"],
                    item["modified"],
                    previous.get("manifest_updated_at"),
                ],
                runtime.settings,
            )
            if await cached(runtime, digest):
                await record(runtime, key, digest, "cached", "复用未变化补丁的配置")
                continue
            catalog = Catalog(config, runtime.job.actor_id, runtime)
            outcome, summary = "fallback", "智能分析未完成，使用原有补丁识别"
            try:
                documents = {}

                async def inspect(
                    args, root=root, source=source, item=item, documents=documents
                ):
                    data = await inspect_file(root, source, item, runtime.settings)
                    documents.update(data)
                    return data

                tools = catalog.tools()
                tools["inspect_patch"] = (
                    tool_spec(
                        "inspect_patch",
                        "Read the patch archive listing and installation documents",
                        object_schema({}),
                    ),
                    inspect,
                )
                data = await runtime.reason(
                    "patch",
                    {
                        "file": item["relative"],
                        "preferences": runtime.settings.patch_preferences,
                        "sources": [s.source_name for s in catalog.scrapers],
                    },
                    PatchSelection.model_json_schema(),
                    tools,
                )
                proposal = PatchSelection.model_validate(data)
                if proposal.candidate >= len(catalog.results):
                    raise ValueError()
                result = catalog.results[proposal.candidate]
                app_id = (
                    result.source_id
                    if result.source_name == "steam"
                    else result.external_ids.get("steam")
                )
                if not app_id or not str(app_id).isdigit():
                    raise ValueError("缺少经过验证的 Steam ID")
                if previous.get("manifest_status") == "confirmed" and str(
                    previous.get("app_id") or ""
                ) != str(app_id):
                    await record(
                        runtime,
                        key,
                        digest,
                        "review",
                        "新匹配与已配置的游戏不一致，保留原配置",
                    )
                    continue
                name = result.title
                if runtime.settings.patch_steam_name:
                    from scan_patches import _steam_name_for_app_id

                    steam_name = await asyncio.to_thread(_steam_name_for_app_id, app_id)
                    name = steam_name or name
                record_data.update(
                    app_id=str(app_id),
                    game_name=name,
                    type=_guess_type(item["relative"], DEFAULT_TYPE_KEYWORDS),
                )
                summary = proposal.evidence
                src = relative_path(proposal.patch_dir, allow_empty=True)
                dest = relative_path(proposal.target_dir, allow_empty=True)
                text = "\n".join(d["text"] for d in documents.get("documents", []))
                entries = documents.get("tree", [])
                quoted = proposal.instruction_quote.strip()
                has_source = any(
                    e.get("type") == "file"
                    and (not src or e["path"].startswith(src + "/"))
                    for e in entries
                )
                if (
                    proposal.copy_only
                    and documents.get("complete")
                    and len(quoted) >= 12
                    and quoted in text
                    and has_source
                ):
                    if previous.get("manifest_status") != "confirmed":
                        record_data.update(
                            patch_dir=src,
                            target_dir=dest,
                            manifest_status="confirmed",
                            manifest_updated_at=datetime.utcnow().isoformat(),
                        )
                    outcome = "applied"
                else:
                    outcome = "review"
                    summary += "；复制目录依据不足，保持待配置"
            except AgentStopped:
                raise
            except Exception as exc:
                outcome, summary = fallback_details(exc)
                app_id = await asyncio.to_thread(
                    _guess_app_id, item["relative"], Path(item["path"]).name
                )
                app_id, name = await asyncio.to_thread(
                    _enrich_identity, app_id, Path(item["path"]).name
                )
                if app_id and runtime.settings.patch_steam_name:
                    from scan_patches import _steam_name_for_app_id

                    try:
                        name = (
                            await asyncio.to_thread(_steam_name_for_app_id, app_id)
                            or name
                        )
                    except Exception:
                        pass
                record_data.update(
                    app_id=app_id,
                    game_name=name,
                    type=_guess_type(item["relative"], DEFAULT_TYPE_KEYWORDS),
                )
            finally:
                await catalog.close()
            await runtime.check()
            # Re-read before applying so a manual configuration made during analysis wins.
            from scan_patches import load_existing, publish_scan_index
            target = index / "patches.json"
            snapshot = load_existing(target)
            latest = {api._make_patch_id(p): api._normalize_patch_record(p) for p in (snapshot or {}).get("patches", [])}
            if latest.get(key, {}) != previous:
                await record(
                    runtime, key, digest, "review", "分析期间补丁配置已变化，保留原配置"
                )
                continue
            merged = {**previous, **record_data}
            if previous.get("name_locked"):
                merged["game_name"] = previous.get("game_name", "")
            merged.setdefault("patch_dir", "")
            merged.setdefault("target_dir", "")
            merged.setdefault("manifest_status", "pending")
            latest[key] = merged
            try:
                publish_scan_index(target, {"patches": list(latest.values())}, expected=snapshot)
            except SourceUnavailable:
                await record(runtime, key, digest, "review", "补丁索引已变化或正在写入，未覆盖现有记录")
                continue
            by_id[key] = merged
            digest = fingerprint(
                [
                    root.id,
                    item["relative"],
                    item["size"],
                    item["modified"],
                    merged.get("manifest_updated_at"),
                ],
                runtime.settings,
            )
            await record(runtime, key, digest, outcome, summary, {"patch": merged,
                         "fallback_completed": outcome.endswith("fallback") and merged.get("manifest_status") == "confirmed"})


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
                    from api.settings import _load_scan_settings

                    _load_scan_settings(config)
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
                    from api.settings import _load_scan_settings

                    _load_scan_settings(config)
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
    from api.roots import _run_scan
    from api.settings import _mark_auto_scan
    from api.steam_patch import scan_patches_endpoint
    import time

    async with database._session_factory() as session:
        settings, _ = await load_settings(session)
        if not settings.enabled:
            return await _run_scan(config, update_last=True)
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
            _mark_auto_scan(config, time.time())
            if final != 'completed':
                return {'status': final}
            result = {"agent": True}
        else:
            result = await _run_scan(config, update_last=True)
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
            await scan_patches_endpoint(mode="merge", user=None, session=session)
        return result
