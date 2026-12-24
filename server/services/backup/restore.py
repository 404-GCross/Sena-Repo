from __future__ import annotations

import asyncio
import json
import logging
import zipfile
import zlib
from contextlib import ExitStack
from pathlib import Path
from typing import Any

import database as db
from models.file_source import SteamPatchRoot
from models.game import (
    Company,
    Game,
    GameTag,
    GameVersion,
)
from models.ignore_list import IgnoreList
from models.root_directory import RootDirectory
from models.user import User, UserOAuthBinding, UserSession
from services.backup import patch_rules
from services.backup.accounts import _ensure_admin, import_accounts
from services.backup.common import (
    JSON_NAME,
    MEDIA_KEY_RE,
    MEDIA_KINDS,
    MEDIA_OVERWRITE,
    MODE_REPLACE,
    SCOPE_ALL,
    SCOPE_LIBRARY,
    SCOPE_PATCH,
    _has_library_section,
    media_dirs,
)
from services.backup.journal import _RestoreJournal, _write_text_atomic
from services.backup.library import (
    import_file_sources,
    import_library,
    import_patch_roots,
)
from services.file_source import canonical_source_path
from sqlalchemy import delete, select, text
from utils import backup_limits
from utils.log_redaction import redact_exception
from utils.operation_error import fail
from utils.process_lock import process_lock, scan_lock_path
from utils.secrets import (
    SCRAPER_SECRET_KEYS,
    encrypt_secret,
    is_encrypted,
)

logger = logging.getLogger(__name__)


def apply_media(
    config,
    archive: Path,
    manifest: dict[str, dict[str, Any]],
    journal: "_RestoreJournal",
) -> dict[str, set[str]]:
    """Copy archived media into place; names are content keys, so nothing is clobbered."""
    available: dict[str, set[str]] = {kind: set() for kind in MEDIA_KINDS}
    if not archive.is_file() or not zipfile.is_zipfile(archive):
        return available
    directories = media_dirs(config)
    with backup_limits.open_backup_zip(archive) as source:
        budget = backup_limits.ExpandedBudget(source.getinfo(JSON_NAME).file_size)
        names = set(source.namelist())
        for kind in MEDIA_KINDS:
            target_dir = directories[kind]
            for key in (manifest.get(kind) or {}):
                if not MEDIA_KEY_RE.match(str(key)):
                    continue
                entry = f"media/{kind}/{key}"
                if entry not in names:
                    continue
                available[kind].add(key)
                target_dir.mkdir(parents=True, exist_ok=True)
                destination = (target_dir / key).resolve()
                try:
                    destination.relative_to(target_dir.resolve())
                except ValueError:
                    continue
                if destination.is_file():
                    continue
                created = False
                try:
                    with open(destination, "xb") as dst:
                        created = True
                        journal.record_media(destination)
                        backup_limits.copy_zip_entry(
                            source, entry, dst, backup_limits.MAX_MEDIA_BYTES, budget
                        )
                except BaseException:
                    if created:
                        destination.unlink(missing_ok=True)
                    raise
    return available


def import_settings(config, settings: dict[str, Any], journal: "_RestoreJournal") -> list[str]:
    """Write scan/scraper settings back and apply them to the running config."""
    notes: list[str] = []
    if not isinstance(settings, dict) or not settings:
        return notes
    data_dir = Path(config.data_path)
    scan = settings.get("scan")
    if isinstance(scan, dict) and scan:
        path = data_dir / "scan_settings.json"
        journal.record_file(path)
        _write_text_atomic(path, json.dumps(scan, ensure_ascii=False, indent=2), preserve_mode=True)
        from services.scan_settings import load_scan_settings

        load_scan_settings(config)
        notes.append("扫描设置: 已恢复并生效")
    scraper = settings.get("scraper")
    if isinstance(scraper, dict) and scraper:
        payload = dict(scraper)
        for key in SCRAPER_SECRET_KEYS:
            value = payload.get(key)
            if isinstance(value, str) and value and not is_encrypted(value):
                payload[key] = encrypt_secret(value)
        path = data_dir / "scraper_config.json"
        journal.record_file(path)
        _write_text_atomic(path, json.dumps(payload, indent=2, ensure_ascii=False))
        from config import reload_persisted_scraper_config

        reload_persisted_scraper_config(config)
        notes.append("刮削设置: 已恢复并生效（凭据已按本机密钥重新加密）")
    custom_regex = settings.get("custom_regex")
    if isinstance(custom_regex, list):
        if _apply_custom_regex(config, custom_regex, journal):
            notes.append("自定义分类正则: 已写入 config.yaml")
    return notes


def _config_yaml_path() -> Path:
    server_dir = Path(__file__).resolve().parents[2]
    from config import _parse_args

    configured = Path(_parse_args().config)
    if configured.is_absolute():
        return configured
    candidate = server_dir / configured
    return candidate if candidate.is_file() else configured


def _apply_custom_regex(config, entries: list[Any], journal: "_RestoreJournal") -> bool:
    import yaml
    from config import CustomRegex

    cleaned = [
        {
            "pattern": str(item.get("pattern") or "").strip(),
            "platform": str(item.get("platform") or "").strip(),
            "description": str(item.get("description") or ""),
        }
        for item in entries
        if isinstance(item, dict) and str(item.get("pattern") or "").strip()
    ]
    path = _config_yaml_path()
    try:
        data = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    except (OSError, yaml.YAMLError):
        data = {}
    if not isinstance(data, dict):
        data = {}
    data["custom_regex"] = cleaned
    journal.record_file(path)
    _write_text_atomic(path, yaml.safe_dump(data, allow_unicode=True, sort_keys=False), preserve_mode=True)
    config.custom_regex = [
        CustomRegex(
            pattern=item["pattern"],
            platform=item["platform"],
            description=item["description"],
        )
        for item in cleaned
        if item["platform"].strip()
    ]
    return bool(cleaned)


async def _clear_selected(
    session, *, wants_patch: bool, wants_library: bool, wipe_accounts: bool
) -> None:
    if wants_patch:
        await session.execute(delete(SteamPatchRoot))
    if wants_library:
        await session.execute(delete(GameTag))
        await session.execute(delete(GameVersion))
        await session.execute(delete(Game))
        await session.execute(delete(Company))
        await session.execute(delete(IgnoreList))
        await session.execute(delete(RootDirectory))
        if wipe_accounts:
            await session.execute(delete(UserSession))
            await session.execute(delete(UserOAuthBinding))
            await session.execute(delete(User))
    await session.flush()


class SetupAlreadyInitialized(RuntimeError):
    pass


async def _restore_thread(function, *args):
    from functools import partial

    worker = asyncio.get_running_loop().run_in_executor(None, partial(function, *args))
    try:
        return await asyncio.shield(worker)
    except asyncio.CancelledError:
        # A cancelled await does not stop a thread writing restore files.
        while not worker.done():
            try:
                await asyncio.shield(worker)
            except asyncio.CancelledError:
                continue
            except Exception:
                break
        if not worker.cancelled():
            worker.exception()
        raise


async def apply_restore(config, archive: Path, payload: dict[str, Any], *,
                        scope: str, mode: str, media_policy: str,
                        require_uninitialized: bool = False) -> dict[str, Any]:
    lines: list[str] = []
    stats: dict[str, int] = {}
    wants_patch = scope in {SCOPE_ALL, SCOPE_PATCH}
    wants_library = scope in {SCOPE_ALL, SCOPE_LIBRARY} and _has_library_section(
        payload["library"]
    )
    replace = mode == MODE_REPLACE

    lock_path = Path(config.data_path or "/data") / ".restore.lock"
    with ExitStack() as stack:
        acquired = stack.enter_context(process_lock(lock_path, blocking=False))
        if not acquired:
            fail("另一个恢复任务正在进行，请稍后再试", 4)
        scan_idle = stack.enter_context(
            process_lock(scan_lock_path(config.data_path), blocking=False)
        )
        if not scan_idle:
            fail("扫描任务正在进行，请稍后再试", 4)
        if wants_patch and payload["rules"]:
            from services.patch_index import patch_index_lock
            stack.enter_context(patch_index_lock(patch_rules.patch_index_path(config)))
        journal = None
        database_committed = False
        try:
            async with db._session_factory() as session:
                await session.execute(text("BEGIN IMMEDIATE"))
                had_admin = (
                    await session.execute(select(User.id).where(User.role == "admin"))
                ).scalars().first() is not None
                if require_uninitialized and had_admin:
                    raise SetupAlreadyInitialized()
                backup_limits.check_restore_space(
                    config, archive, payload["media"] if wants_library else None
                )
                journal = _RestoreJournal.begin(config)
                logger.info(
                    "Restore started: scope=%s mode=%s media=%s", scope, mode, media_policy
                )
                available_media = {kind: set() for kind in MEDIA_KINDS}
                if wants_library:
                    available_media = await _restore_thread(
                        apply_media, config, archive, payload["media"], journal
                    )
                account_entries = payload["accounts"].get("users") or []
                wiped_accounts = replace and wants_library and bool(account_entries)
                source_stats: dict[str, int] = {}
                if replace:
                    await _clear_selected(
                        session,
                        wants_patch=wants_patch,
                        wants_library=wants_library,
                        wipe_accounts=wiped_accounts,
                    )

                if wants_library or wants_patch:
                    source_stats, source_map, _ = await import_file_sources(
                        session,
                        (payload["library"].get("file_sources") or []),
                        replace=replace,
                    )
                else:
                    source_map = {}

                library_stats: dict[str, int] = {}
                if wants_library:
                    library_stats, library_notes = await import_library(
                        config,
                        session,
                        payload["library"],
                        replace=replace,
                        source_map=source_map,
                        available_media=available_media,
                        overwrite_media=media_policy == MEDIA_OVERWRITE,
                    )
                else:
                    library_notes = []

                patch_root_stats: dict[str, int] = {}
                if wants_patch:
                    patch_root_stats, patch_notes = await import_patch_roots(
                        session, payload["patch_roots"], source_map
                    )
                else:
                    patch_notes = []

                account_stats: dict[str, int] = {}
                if wants_library:
                    account_stats, account_notes = await import_accounts(
                        config, session, payload["accounts"],
                        available_media=available_media,
                    )
                    if isinstance(payload['settings'].get('agent'), dict):
                        from models.agent import AgentConfig
                        from schemas.agent import AgentSettings
                        agent_data = AgentSettings.model_validate({
                            **payload['settings']['agent'], 'enabled': False,
                            'api_key': '', 'proxy_password': '', 'proxy_username': '',
                        }).model_dump()
                        agent = await session.get(AgentConfig, 1)
                        if agent is None:
                            agent = AgentConfig(id=1, revision=0)
                            session.add(agent)
                        agent.settings = agent_data
                        agent.model_pause = None
                        agent.revision += 1
                else:
                    account_notes = []

                if wants_library and (account_entries or had_admin):
                    await _ensure_admin(session)
                stats.update(source_stats)
                stats.update(library_stats)
                stats.update(patch_root_stats)
                stats.update(account_stats)
                stats["media_written"] = sum(len(items) for items in available_media.values())

                if wants_patch and (
                    payload["rules"] or payload["keywords"] or payload["patch_roots"]
                ):
                    patch_lines, patch_stats = await _restore_thread(
                        _apply_patch_files,
                        config,
                        payload,
                        mode,
                        journal,
                        source_map,
                    )
                    stats.update(patch_stats)
                    lines.extend(patch_lines)

                if wants_library:
                    lines.append(
                        "文件源: "
                        f"{stats.get('sources_new', 0)} 新建/"
                        f"{stats.get('sources_updated', 0)} 更新"
                    )
                    lines.append(
                        "游戏库: "
                        f"目录库 {stats.get('roots_new', 0)} 新建/"
                        f"{stats.get('roots_matched', 0)} 匹配，"
                        f"游戏 {stats.get('games_new', 0)} 新增/"
                        f"{stats.get('games_updated', 0)} 更新/"
                        f"{stats.get('games_skipped', 0)} 跳过，"
                        f"版本 {stats.get('versions_new', 0)} 新增/"
                        f"{stats.get('versions_updated', 0)} 更新，"
                        f"标签 {stats.get('tags_new', 0)} 新增（关联 {stats.get('game_tags', 0)}）"
                    )
                    lines.append(
                        f"账号: {stats.get('users_new', 0)} 新增/"
                        f"{stats.get('users_updated', 0)} 更新，"
                        f"失效登录态 {stats.get('sessions_revoked', 0)} 个"
                    )
                    for note in (library_notes + account_notes)[:10]:
                        lines.append(f"注意: {note}")
                    lines.extend(import_settings(config, payload.get("settings") or {}, journal))

                if wants_patch and patch_root_stats:
                    lines.append(
                        "补丁库目录: "
                        f"{patch_root_stats.get('patch_roots_new', 0)} 新建/"
                        f"{patch_root_stats.get('patch_roots_matched', 0)} 匹配"
                        + (
                            f"，跳过 {patch_root_stats['patch_roots_skipped']}"
                            if patch_root_stats.get("patch_roots_skipped")
                            else ""
                        )
                    )
                for note in patch_notes[:5]:
                    lines.append(f"注意: {note}")

                await session.commit()
                database_committed = True

            journal.finish()
        except BaseException as exc:
            if journal is None:
                if isinstance(exc, backup_limits.BackupLimitError):
                    fail(str(exc), 3)
                raise
            rollback_lines = await _restore_thread(
                lambda: journal.rollback(restore_database=database_committed)
            )
            for line in rollback_lines:
                logger.warning(line)
            journal.finish()
            logger.error(
                "Restore failed: error=%s rollback=%s",
                redact_exception(exc),
                "clean" if not rollback_lines else "partial",
            )
            # Put the in-memory settings back in sync with the restored files.
            try:
                from config import reload_persisted_scraper_config
                from services.scan_settings import load_scan_settings

                load_scan_settings(config)
                reload_persisted_scraper_config(config)
            except Exception:
                pass
            if isinstance(exc, (backup_limits.BackupLimitError, zipfile.BadZipFile, zlib.error)):
                fail("备份展开失败，文件损坏或超过安全限制", 3)
            raise

    return {
        "lines": lines,
        "stats": stats,
        "relogin_required": bool(stats.get("sessions_revoked") or wiped_accounts),
    }


def _resolve_rules(
    rules: list[dict[str, Any]], source_map: dict[str, int]
) -> tuple[list[dict[str, Any]], list[str]]:
    """Point backup rules at the restored file sources and rebuild their paths."""
    resolved: list[dict[str, Any]] = []
    notes: list[str] = []
    for item in rules:
        identity = dict(item.get("identity") or {})
        rule = dict(item.get("rule") or {})
        source_key = identity.pop("source_key", None)
        if str(identity.get("source_type") or "local") == "openlist":
            source_id = source_map.get(str(source_key)) if source_key else None
            if source_id is None:
                notes.append(
                    f"缺少 OpenList 文件源「{identity.get('source_name') or source_key}」，"
                    f"已跳过补丁规则 {identity.get('display_file') or identity.get('file')}"
                )
                continue
            remote = identity.get("source_path") or identity.get("file")
            identity["source_id"] = source_id
            identity["file"] = canonical_source_path("openlist", source_id, remote)
            identity["patch_id"] = f"openlist|{source_id}|{remote}"
        else:
            identity["source_id"] = None
        resolved.append({"identity": identity, "rule": rule})
    return resolved, notes


def _apply_patch_files(config, payload: dict[str, Any], mode: str,
                       journal: "_RestoreJournal",
                       source_map: dict[str, int]) -> tuple[list[str], dict[str, int]]:
    lines: list[str] = []
    stats: dict[str, int] = {"rules_imported": 0, "rules_added": 0}
    rules, rule_notes = _resolve_rules(payload["rules"], source_map)
    for note in rule_notes[:5]:
        lines.append(f"注意: {note}")
    if rules:
        index_path = patch_rules.patch_index_path(config)
        journal.record_file(index_path)
        if index_path.is_file():
            index_data = patch_rules.load_patch_index(index_path)
            patches, rule_stats = patch_rules.preview_restore(
                index_data["patches"], rules, replace=(mode == MODE_REPLACE)
            )
        else:
            index_data = {"patches": []}
            patches, rule_stats = patch_rules.materialise_rules(rules)
            lines.append("补丁索引不存在，已按备份内容重建；下次扫描补丁库会自动补全文件信息")
        index_data["patches"] = patches
        patch_rules.write_json(index_path, index_data)
        stats["rules_imported"] = rule_stats["imported"]
        stats["rules_added"] = rule_stats.get("added", 0)
        lines.append(
            f"补丁规则: 写入 {rule_stats['imported']} 条"
            f"（补全 {rule_stats.get('added', 0)}，变更 {rule_stats['changed']}，"
            f"冲突 {len(rule_stats['conflicts'])}，未匹配 {len(rule_stats['unmatched'])}）"
        )
    keywords = payload["keywords"]
    if keywords:
        keywords_path = patch_rules.keywords_path(config)
        journal.record_file(keywords_path)
        patch_rules.write_json(keywords_path, keywords)
        lines.append(f"补丁类型关键词: 已写入 {len(keywords)} 组")
    return lines, stats
