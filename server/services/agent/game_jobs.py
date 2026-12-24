from __future__ import annotations

import asyncio
import logging
import time
from collections import Counter

import httpx
from config import load_config, reload_persisted_scraper_config
from models.game import GameVersion, PlatformCategory
from services.agent.backgrounds import AgentBackgroundPolicy
from services.agent.covers import COVER_POLICY_VERSION
from services.agent.game_scan import (
    RECHECK_SECONDS,
    GameScanState,
    ModelAttempts,
    ModelCooldown,
)
from services.agent.job_records import (
    cached,
    fallback_details,
    legacy_game_digest,
    record,
)
from services.agent.metadata import (
    Catalog,
    _anchor_matches,
    anchor_conflict_reason,
    select_metadata,
)
from services.agent.nsfw import inspect_game_images
from services.agent.providers import ModelError
from services.library_identity import (
    ID_FIELDS,
)
from services.scraper.orchestrator import _apply_result, scrape_single_game
from sqlalchemy import select
from utils.log_redaction import redact_text

logger = logging.getLogger(__name__)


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
