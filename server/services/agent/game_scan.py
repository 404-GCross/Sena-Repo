"""Incremental decisions stored with the last game scan result."""

import copy
import hashlib
import json
import re
import time
from datetime import timezone
from pathlib import Path

from sqlalchemy import select, update

from models.agent import AgentJob, AgentResult
from models.game import Game, GameVersion, PlatformCategory
from services.agent.covers import COVER_POLICY_VERSION, LEGACY_IMAGE_POLICY, PREVIOUS_COVER_POLICY_VERSION
from services.agent.providers import ModelError, ModelHTTPError
from services.library_identity import ID_FIELDS
from services.platforms import load_platform_rules
from utils.regex_patterns import DEFAULT_PLATFORM, match_platform_rule


RECHECK_SECONDS = 24 * 60 * 60
RECHECK_DAYS = (1, 3, 7, 30)

PLATFORM_SCHEMA = {
    'type': 'object', 'required': ['platforms'],
    'properties': {'platforms': {'type': 'object', 'additionalProperties': {
        'type': 'object', 'required': ['platform', 'marker'],
        'properties': {'platform': {'type': 'string'}, 'marker': {'type': 'string'}},
    }}},
}


def platform_decisions(reply, batch, categories):
    choices = reply.get('platforms')
    offered = {str(v.id): v.filename.casefold() for v, _ in batch}
    if not isinstance(choices, dict) or choices.keys() - offered.keys():
        raise ValueError('无效的版本 ID')
    verified = {}
    for key, choice in choices.items():
        if not isinstance(choice, dict) or not isinstance(choice.get('platform'), str) or choice['platform'] not in categories:
            raise ValueError('无效的平台分类')
        marker = choice.get('marker')
        if not isinstance(marker, str):
            raise ValueError('缺少平台标记')
        marker = marker.strip().casefold()
        if len(marker) < 2 or marker not in offered[key] or marker.strip('.') in {'zip', '7z', 'rar', 'tar', 'gz', 'xz'}:
            continue
        if choice['platform'] == DEFAULT_PLATFORM and not re.search(
            r'(?<![a-z0-9])(?:pc|windows|win(?:32|64)?|linux|macos|steam)(?![a-z0-9])|\.exe\b|电脑版', marker
        ):
            continue
        verified[key] = choice['platform']
    return verified


def digest(*values):
    return hashlib.sha256(json.dumps(values, ensure_ascii=False, sort_keys=True).encode()).hexdigest()


class ModelCooldown(ModelError):
    def __init__(self, stage, until):
        self.until = until
        super().__init__(f"{stage} 相同输入连续两次 HTTP 400，延后至 {time.strftime('%Y-%m-%d %H:%M', time.localtime(until))} 重试")


class ModelAttempts:
    def __init__(self, runtime, failures, evidence):
        self.runtime = runtime
        self.failures = failures
        self.evidence = evidence
        self.failed_stages = set()
        self.deferred = {}

    def before(self, stage, context, images):
        key = digest(stage, self.runtime.revision, self.evidence, context,
                     [hashlib.sha256(image.encode()).hexdigest() for image in images or []])
        until = self.failures.get(key, {}).get('until', 0)
        if not (self.runtime.job.request.get('retry') or self.runtime.job.request.get('artwork')) and until > time.time():
            self.runtime.scan_counts['cooldowns'] += 1
            self.failed_stages.add(stage)
            self.deferred[stage] = until
            raise ModelCooldown(stage, until)
        return key

    def finish(self, key, stage, error=None):
        if error is not None:
            self.failed_stages.add(stage)
        previous = self.failures.pop(key, {})
        if isinstance(error, ModelHTTPError) and error.status == 400 and not error.configuration_error:
            count = previous.get('count', 0) + 1
            self.failures[key] = {'stage': stage, 'count': count, 'until': time.time() + RECHECK_SECONDS if count >= 2 else 0}
            if count >= 2:
                self.deferred[stage] = self.failures[key]['until']
            if len(self.failures) > 128:
                del self.failures[next(iter(self.failures))]


class GameScanState:
    @staticmethod
    def result_key(game):
        return digest('game-scan-v1', game.id, game.root_id, game.folder_path)

    def __init__(self, runtime, game, config, versions):
        self.runtime = runtime
        self.game = game
        self.config = config
        self.versions = versions
        self.key = self.result_key(game)
        self.data = {}
        self.platform_error = ''

    @property
    def forced(self):
        return bool(self.runtime.job.request.get('retry') or self.runtime.job.request.get('artwork'))

    def metadata_key(self):
        game, settings = self.game, self.runtime.settings
        anchors = [getattr(game, key) for key in ID_FIELDS]
        files = [] if any(anchors) else [(v.filename, v.file_size) for v in self.versions]
        return digest(game.name, game.name_locked, game.description, game.developer, game.alias,
                      game.release_date, game.length, game.length_minutes,
                      anchors, files,
                      self.config.scrapers.scraper_order, self.config.scrapers.enabled_scrapers,
                      settings.model_dump(include={'provider', 'protocol', 'base_url', 'model', 'preferences',
                                                   'translate_description', 'name_language', 'update_mode'}))

    def image_reference(self, kind):
        path = self.game.cover_path if kind == 'cover' else self.game.bg_path
        if path and Path(path).is_absolute():
            directory = self.config.covers_path if kind == 'cover' else self.config.backgrounds_path
            if Path(path).parent == directory and not Path(path).is_file():
                return None
        return path

    def image_key(self, kind, *, policy=None):
        prefs = {'background_preference'} if kind == 'background' else {'cover_language', 'cover_fallback',
                 'portrait', 'high_resolution', 'vision'}
        # Keep the existing background fingerprint across cover-only policy changes.
        version = COVER_POLICY_VERSION if kind == 'cover' else LEGACY_IMAGE_POLICY
        return digest(self.metadata_key(), self.image_reference(kind), policy or version,
                      self.runtime.settings.model_dump(include=prefs))

    async def load(self, legacy_digest):
        session = self.runtime.session
        latest = (await session.execute(select(AgentResult.id, AgentResult.data).where(AgentResult.fingerprint == self.key)
                                        .order_by(AgentResult.id.desc()).limit(1))).first()
        if latest is not None:
            self.data = copy.deepcopy(latest.data.get('scan_state') or {})
            if latest.data.get('cover_checks') and self.data.get('cover'):
                self.data['cover']['evidence_id'] = latest.id
            return
        # Legacy partial records also prove the work selection when only artwork failed.
        previous = (await session.execute(select(AgentResult, AgentJob.created_at).join(AgentJob, AgentJob.id == AgentResult.job_id).where(
            AgentResult.fingerprint == legacy_digest, AgentResult.key == str(self.game.id),
            AgentJob.kind.in_(['game', 'scrape']),
            AgentResult.status.in_(['applied', 'partial']), AgentResult.data['game_id'].as_integer() == self.game.id,
        ).order_by(AgentResult.id.desc()).limit(1))).first()
        if not previous:
            return
        previous, started = previous
        info = previous.data
        source = info.get('source')
        enabled_source = 'vndb_kana' if source == 'vndb' else source
        if enabled_source not in self.config.scrapers.enabled_scrapers:
            return
        # The legacy digest did not include the scraper source order or enabled set.
        config_stamp = getattr(self.config, '_scraper_config_stamp', None) or 0
        if config_stamp > started.replace(tzinfo=timezone.utc).timestamp() * 1e9:
            return
        field = 'vndb_id' if source in ('vndb', 'vndb_kana') else f'{source}_id'
        if field not in ID_FIELDS or not getattr(self.game, field):
            return
        selected = (info.get('cover_decision') or {}).get('source_id')
        if selected and str(selected).removeprefix('v') != str(getattr(self.game, field)).removeprefix('v'):
            return
        if not selected and self.game.updated_at and self.game.updated_at > started:
            return
        self.data.update(metadata=self.metadata_key(), source=source)
        if not self.game.description or not self.game.developer:
            self.data['metadata_retry_at'] = time.time() + RECHECK_SECONDS
        if previous.status == 'applied':
            for kind in ('cover', 'background'):
                if self.image_reference(kind):
                    self.completed_image(kind)

    @property
    def image_error(self):
        return 'cover_quality' in self.runtime.model_attempts.failed_stages

    def completed_image(self, kind, pending='', *, retry_soon=False, review=False, candidates=None):
        old = self.data.get(kind, {})
        current = self.image_key(kind)
        stamp = digest(candidates) if candidates is not None else None
        same = old.get('input') == current and old.get('candidates') == stamp
        misses = 0
        if pending and not retry_soon:
            misses = min(len(RECHECK_DAYS), 1 + (old.get('misses', 0) if same and not self.forced else 0))
        self.data[kind] = {
            'input': current, 'pending': pending, 'candidates': stamp, 'misses': misses,
            'issue': ('failed' if retry_soon else 'review' if review else 'incomplete') if pending else None,
            'retry_at': time.time() + RECHECK_SECONDS * RECHECK_DAYS[misses - 1] if misses else 0,
        }
        if pending and old.get('evidence_id') and same:
            self.data[kind]['evidence_id'] = old['evidence_id']

    def complete_cover(self, catalog, pending, *, write_failed=False):
        checks = catalog.cover_checks
        images = sorted({c['sha256'] for c in checks if c.get('sha256')})
        ambiguous = any(c.get('edition_conflict') or c.get('identity') in ('mismatch', 'unknown')
                        or (c.get('layout') == 'single_cover' and c.get('rejection') and not c.get('identity_verified'))
                        for c in checks)
        self.completed_image('cover', pending, candidates=images, review=ambiguous,
                             retry_soon=write_failed or self.image_error or catalog.cover_checker.unavailable
                             or catalog.source_unavailable or any(c.get('rejection') == '视觉复核未完成' for c in checks))

    def complete_background(self, policy, catalog):
        if not policy.saved and not self.image_reference('background'):
            if catalog.source_unavailable:
                policy.note('背景资料源请求异常', transient=True)
            enabled = {'vndb' if s.source_name == 'vndb_kana' else s.source_name for s in catalog.scrapers}
            disabled = [f.removesuffix('_id') for f in ID_FIELDS if getattr(self.game, f) and f.removesuffix('_id') not in enabled]
            if disabled:
                policy.note('其他已绑定来源未启用：' + '、'.join(disabled))
        pending = not policy.saved and (not self.image_reference('background') or bool(policy.attempted))
        self.completed_image('background', policy.pending_reason() if pending else '',
                             retry_soon=policy.transient, review=policy.conflict,
                             candidates=sorted(policy.attempted))
        self.data['background']['checks'] = policy.checks

    def image_due(self, kind):
        old = self.data.get(kind, {})
        current = self.image_key(kind)
        if old.get('input') != current:
            if (kind == 'cover' and self.image_reference(kind)
                    and any(old.get('input') == self.image_key(kind, policy=p) for p in (PREVIOUS_COVER_POLICY_VERSION, 'work-edition-cover-v4', LEGACY_IMAGE_POLICY))):
                old['input'] = current
                return bool(old.get('pending')) and (self.forced or time.time() >= old.get('retry_at', 0))
            if self.image_reference(kind) and self.runtime.settings.update_mode != 'overwrite':
                self.completed_image(kind)
                return False
            return True
        return bool(old.get('pending')) and (self.forced or time.time() >= old.get('retry_at', 0))

    async def platforms(self, categories):
        session = self.runtime.session
        if not any(v.platform_is_fallback for v in self.versions):
            self.data.pop('platforms', None)
            return
        rules = await load_platform_rules(session, self.config)
        settings = self.runtime.settings
        policy = digest('platform-v1', sorted(categories),
                        settings.provider, settings.protocol, settings.model, settings.base_url, settings.preferences)
        previous = self.data.get('platforms', {})
        checked = {}
        pending = []
        for v in self.versions:
            if not v.platform_is_fallback:
                continue
            stamp = digest(policy, v.filename, v.file_path, v.file_size, v.checksum, v.source_id, v.source_path, v.source_revision)
            key = str(v.id)
            category = match_platform_rule(v.filename, rules)
            if category:
                self.runtime.scan_counts['platform_rechecks'] += 1
                await self._set_platform(v, category)
            elif not self.forced and previous.get(key) == stamp:
                checked[key] = stamp
            else:
                self.runtime.scan_counts['platform_rechecks'] += 1
                pending.append((v, stamp))
        self.data['platforms'] = checked
        for start in range(0, len(pending), 100):
            batch = pending[start:start + 100]
            files = [{'id': v.id, 'filename': v.filename, 'size': v.file_size} for v, _ in batch]
            try:
                context = {'files': files, 'allowed_platforms': sorted(categories), 'preferences': settings.preferences,
                           'evidence_id': digest([stamp for _, stamp in batch])}
                reply = await self.runtime.reason('platform', context, PLATFORM_SCHEMA)
                choices = platform_decisions(reply, batch, categories)
            except (ModelError, ValueError) as exc:
                self.platform_error = str(exc) if isinstance(exc, ModelError) else '平台判定未通过校验'
                continue
            rules = await load_platform_rules(session, self.config)
            for v, stamp in batch:
                platform = match_platform_rule(v.filename, rules) or choices.get(str(v.id))
                if platform:
                    await self._set_platform(v, platform)
                else:
                    checked[str(v.id)] = stamp
        await session.commit()

    async def _set_platform(self, version, platform):
        await self.runtime.session.execute(update(GameVersion).where(
            GameVersion.id == version.id, GameVersion.game_id == self.game.id, GameVersion.platform_is_fallback.is_(True),
            GameVersion.filename == version.filename, GameVersion.file_path == version.file_path,
            GameVersion.file_size == version.file_size, GameVersion.checksum == version.checksum,
            GameVersion.source_revision == version.source_revision,
            GameVersion.source_id == version.source_id, GameVersion.source_path == version.source_path,
            GameVersion.game_id.in_(select(Game.id).where(Game.metadata_locked.is_(False), Game.is_deleted.is_(False))),
            select(PlatformCategory.id).where(PlatformCategory.name == platform).exists(),
        ).values(platform=platform, platform_is_fallback=False).execution_options(synchronize_session='fetch'))
