import json
import io
import tempfile
import time
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import AsyncMock, patch

import httpx
from PIL import Image
from sqlalchemy import select
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

import config
from database import Base
from models.agent import AgentJob, AgentResult
from models.game import Game, GameVersion, PlatformCategory, PlatformCategoryRule
from models.root_directory import RootDirectory
from schemas.agent import AgentSettings
from services.agent.discovery import discovery_batches, discovery_digest
from services.agent.game_jobs import scrape_game
from services.agent.job_records import legacy_game_digest, start_item
from services.agent.covers import CoverAsset, CoverDecision, PREVIOUS_COVER_POLICY_VERSION
from services.agent.cover_history import CoverHistory
from services.agent.game_scan import GameScanState
from services.agent.images import image_preview
from services.agent.providers import ModelClient, ModelHTTPError
from services.agent.results import item_index, public_result_data
from services.agent.runtime import Runtime, set_model_pause
from services.agent.settings import save_settings
from services.scraper.base import ScraperResult


class IncrementalScanTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.config = config.Config(data_path=tmp.name)
        self.config._scraper_config_stamp = None
        app_config = patch.object(config, '_cached_config', self.config)
        app_config.start()
        self.addCleanup(app_config.stop)
        self.engine = create_async_engine('sqlite+aiosqlite:///:memory:')
        async with self.engine.begin() as conn:
            await conn.run_sync(Base.metadata.create_all)
        self.session = async_sessionmaker(self.engine, expire_on_commit=False)()
        self.settings = AgentSettings(enabled=True, model='fixture', vision=True)
        self.revision = await save_settings(self.session, self.settings)
        root = RootDirectory(path='/fixture')
        self.mobile = PlatformCategory(name='Mobile')
        self.session.add_all([root, self.mobile, PlatformCategory(name='PC')])
        await self.session.flush()
        self.game = Game(root_id=root.id, folder_path='/fixture/game', name='Edition', steam_id='42',
                         description='Existing text', developer='Studio', cover_path='cover.jpg', bg_path='bg.jpg')
        self.session.add(self.game)
        await self.session.flush()
        self.version = self.version_named('Original.zip')
        await self.session.commit()
        self.source = AsyncMock()
        self.source.source_name = 'steam'
        self.source.search.return_value = [ScraperResult(source_name='steam', source_id='42', title='Edition')]
        sources = patch('services.agent.metadata._build_scrapers', return_value=[self.source])
        sources.start()
        self.addCleanup(sources.stop)
        self.calls = Counter()
        self.error = None
        self.files_seen = []
        model = patch.object(ModelClient, 'turn', side_effect=self.turn)
        model.start()
        self.addCleanup(model.stop)

    async def asyncTearDown(self):
        await self.session.close()
        await self.engine.dispose()

    def version_named(self, name, fallback=True):
        version = GameVersion(game_id=self.game.id, file_path='/fixture/' + name, filename=name,
                              file_size=11, platform='PC', platform_is_fallback=fallback)
        self.session.add(version)
        return version

    async def turn(self, messages, tools):
        if messages[0]['content'].startswith('Classify only'):
            self.calls['platform'] += 1
            self.files_seen.append([v['filename'] for v in json.loads(messages[1]['content'])['files']])
            name, args = 'submit', {'platforms': {}}
        else:
            self.calls['metadata'] += 1
            if self.error:
                raise self.error
            if messages[-1]['role'] != 'tool':
                name, args = 'search', {'query': 'Edition'}
            else:
                name, args = 'submit', {'candidate': 0, 'evidence': 'validated edition'}
        return {'role': 'assistant', 'content': '', 'calls': [{'id': 't', 'name': name, 'arguments': args}]}, 10

    async def scan(self, *, retry=False, artwork=None):
        job = AgentJob(kind='game', status='running', request={'game_ids': [self.game.id], 'retry': retry, 'artwork': artwork},
                       item_plan={str(self.game.id): self.game.name})
        self.session.add(job)
        await self.session.commit()
        runtime = Runtime(self.session, job, self.settings, self.revision)
        await start_item(runtime, 'game', self.game.id, self.game.name)
        await scrape_game(runtime, self.game, None)
        result = await self.session.scalar(select(AgentResult).where(AgentResult.job_id == job.id).order_by(AgentResult.id.desc()))
        return runtime, result

    async def test_directory_keys_are_independent_of_sibling_traversal_order(self):
        root = await self.session.get(RootDirectory, self.game.root_id)
        def fingerprints(paths):
            files = [dict(relative=p, id=i, size=1, modified=rev, archive=True) for i, (p, rev) in enumerate(paths)]
            return {folder: discovery_digest(root, root.path, batch, self.settings, [self.source])
                    for folder, batch in discovery_batches(files)}
        old = [('a/two.zip', '1'), ('a/one.zip', '2'), ('b/other.zip', '1')]
        before = fingerprints(old)
        after = fingerprints([('new/game.zip', '1'), *reversed(old)])
        self.assertEqual(before, {k: after[k] for k in before})
        self.assertNotEqual(before['a'], fingerprints([('a/two.zip', '2'), *old[1:]])['a'])

    async def test_configuration_pause_blocks_all_stages_until_probe_or_revision(self):
        self.error = ModelHTTPError(400, 'chat', 'model_not_found', 'fixture')
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            first, row = await self.scan()
            self.assertEqual(first.job.calls, 1)
            self.assertFalse(row.data['scan_state']['bad_requests'])
            self.assertEqual((await self.scan(retry=True))[0].job.calls, 0)
            await set_model_pause(self.session, self.revision)
            self.error = ModelHTTPError(403, 'chat', 'fixture', 'fixture')
            self.assertEqual((await self.scan())[0].job.calls, 1)
            self.assertEqual((await self.scan())[0].job.calls, 0)
            self.revision = await save_settings(self.session, self.settings)
            self.error = None
            self.assertGreater((await self.scan())[0].job.calls, 0)

    async def test_temporary_failures_obey_retry_after_and_count_only_real_attempts(self):
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            self.error = ModelHTTPError(429, 'chat', 'rate_limit_exceeded', 'fixture', 120)
            self.assertEqual((await self.scan())[0].job.calls, 1)
            self.assertEqual((await self.scan())[0].job.calls, 0)
            await set_model_pause(self.session, self.revision)
            self.error = ModelHTTPError(502, 'chat', 'fixture', 'fixture')
            runtime, _ = await self.scan()
            self.assertEqual(runtime.job.calls, 3)
            self.assertEqual(self.calls, {'metadata': 4})

    async def test_background_backoff_and_forced_stage_do_not_touch_platform_or_metadata(self):
        self.game.bg_path = None
        await self.session.commit()
        now = int(time.time())
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            for days in [1, 3, 7, 30, 30]:
                with patch('services.agent.game_scan.time.time', return_value=now):
                    runtime, row = await self.scan()
                    self.assertEqual(row.status, 'partial')
                    self.assertEqual(row.data['missing_fields'], ['background'])
                    self.assertEqual(row.data['image_retry_at']['background'], now + days * 86400)
                    self.assertEqual((await item_index(self.session, runtime.job, detailed=True)).counts, {'incomplete': 1})
                    self.source.search.reset_mock()
                    await self.scan()
                    self.source.search.assert_not_awaited()
                now += days * 86400
            before = self.calls.copy()
            self.source.search.reset_mock()
            _, row = await self.scan(artwork='background')
            self.source.search.assert_awaited_once_with('42')
            self.assertEqual(self.calls, before)
            self.assertEqual(row.data['scan_state']['background']['misses'], 1)
            self.assertIn('未提供背景', row.data['artwork_issues']['background'])

    async def test_unchanged_legacy_game_and_new_versions_only_recheck_platform(self):
        job = AgentJob(kind='game', status='completed', request={})
        self.session.add(job)
        await self.session.flush()
        self.session.add(AgentResult(job_id=job.id, key=str(self.game.id), status='applied', summary='verified',
            fingerprint=legacy_game_digest(self.game, [self.version], self.settings),
            data={'game_id': self.game.id, 'item_kind': 'game', 'source': 'steam'}))
        await self.session.commit()
        first, _ = await self.scan()
        self.assertEqual(first.scan_counts['metadata_reused'], 1)
        second, row = await self.scan()
        self.assertEqual(second.job.calls, 0)
        self.assertEqual(row.status, 'cached')
        self.assertNotIn('scan_state', public_result_data(row))
        self.assertTrue(self.version.platform_is_fallback)
        manual = self.version_named('Manual.zip', False)
        self.version_named('Other.zip')
        await self.session.commit()
        await self.scan()
        self.assertEqual(self.files_seen, [['Original.zip'], ['Other.zip']])
        self.session.add(PlatformCategoryRule(category_id=self.mobile.id, kind='keyword', pattern='Original'))
        await self.session.commit()
        changed, _ = await self.scan()
        self.assertEqual(changed.scan_counts['platform_rechecks'], 1)
        self.assertEqual(changed.job.calls, 0)
        self.assertEqual(self.version.platform, 'Mobile')
        self.assertFalse(self.version.platform_is_fallback)
        self.assertEqual(manual.platform, 'PC')
        self.assertEqual(self.calls['metadata'], 0)

    async def test_two_400s_defer_only_bad_item_and_do_not_run_fallback_again(self):
        self.error = ModelHTTPError(400, 'chat', 'invalid_request_error', '工具调用无效')
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock) as fallback:
            await self.scan()
            await self.scan()
            runtime, row = await self.scan()
            self.assertEqual(runtime.job.calls, 0)
            self.assertEqual(runtime.scan_counts['cooldowns'], 1)
            self.assertEqual(row.status, 'model_fallback')
            self.assertGreater(row.data['retry_at'], time.time())
            self.assertEqual((await item_index(self.session, runtime.job)).states[str(self.game.id)], 'failed')
            self.assertEqual(fallback.await_count, 2)
            self.error = None
            forced, _ = await self.scan(retry=True)
            self.assertGreater(forced.job.calls, 0)
            clean, result = await self.scan()
            self.assertEqual(clean.job.calls, 0)
            self.assertEqual(result.status, 'cached')

    async def test_non_400_breaks_streak_and_changed_config_or_expiry_retries(self):
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            for code in (400, 429, 400, 503, 400, 400):
                self.error = ModelHTTPError(code, 'chat', 'fixture', 'fixture')
                runtime, _ = await self.scan()
                self.assertGreater(runtime.job.calls, 0)
            self.revision = await save_settings(self.session, self.settings)
            self.assertGreater((await self.scan())[0].job.calls, 0)
            await self.scan()
            self.assertEqual((await self.scan())[0].job.calls, 0)
            with patch('services.agent.game_scan.time.time', return_value=time.time() + 86401):
                self.assertGreater((await self.scan())[0].job.calls, 0)

    async def test_missing_artwork_waits_then_only_checks_bound_edition(self):
        self.game.cover_path = None
        await self.session.commit()
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            await self.scan()
            calls = self.calls['metadata']
            self.source.search.reset_mock()
            runtime, row = await self.scan()
            self.assertEqual(runtime.job.calls, 0)
            self.assertEqual(row.status, 'partial')
            self.source.search.assert_not_awaited()
            self.source.search.return_value = [ScraperResult(source_name='steam', source_id='999', title='Unrelated edition')]
            with patch('services.agent.game_scan.time.time', return_value=time.time() + 86401):
                runtime, row = await self.scan()
            self.source.search.assert_awaited_once_with('42')
            self.assertEqual(runtime.scan_counts['artwork_rechecks'], 1)
            self.assertEqual(self.calls['metadata'], calls)
            self.assertEqual(row.status, 'partial')
            self.assertIsNone(self.game.cover_path)
            self.assertEqual(self.game.description, 'Existing text')
            self.game.steam_id = '999'
            await self.session.commit()
            await self.scan()
            self.assertGreater(self.calls['metadata'], calls)

    async def test_http_error_classifies_without_echoing_upstream_request(self):
        real_client = httpx.AsyncClient
        transport = httpx.MockTransport(lambda _: httpx.Response(400, json={'error': {
            'type': 'invalid_request_error', 'message': 'Invalid tool_call_id; prompt=very-private-value'}}))
        with patch('services.agent.providers.httpx.AsyncClient', side_effect=lambda **kw: real_client(transport=transport, **kw)):
            with self.assertRaises(ModelHTTPError) as caught:
                await ModelClient(self.settings).models()
        self.assertIn('invalid_request_error', str(caught.exception))
        self.assertIn('工具', str(caught.exception))
        self.assertNotIn('very-private', str(caught.exception))

    async def test_uncertain_or_manually_overridden_platform_is_not_confirmed(self):
        mobile = self.version_named('Edition[Android].zip')
        manual = self.version_named('Other[Android].zip')
        await self.session.commit()

        async def classify(messages, tools):
            if not messages[0]['content'].startswith('Classify only'):
                return await self.turn(messages, tools)
            manual.platform_is_fallback = False
            await self.session.commit()
            choices = {str(mobile.id): {'platform': 'Mobile', 'marker': 'Android'},
                       str(manual.id): {'platform': 'Mobile', 'marker': 'Android'},
                       str(self.version.id): {'platform': 'PC', 'marker': '.zip'}}
            return {'calls': [{'id': 'p', 'name': 'submit', 'arguments': {'platforms': choices}}]}, 1

        with patch.object(ModelClient, 'turn', side_effect=classify):
            await self.scan()
        self.assertEqual((mobile.platform, mobile.platform_is_fallback), ('Mobile', False))
        self.assertEqual((manual.platform, manual.platform_is_fallback), ('PC', False))
        self.assertTrue(self.version.platform_is_fallback)
        self.assertEqual((await self.scan())[0].job.calls, 0)

    async def test_image_only_retry_writes_verified_bytes_without_touching_text_or_background(self):
        self.game.cover_path = None
        await self.session.commit()
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            await self.scan()
        calls = self.calls['metadata']
        candidate = ScraperResult(source_name='steam', source_id='42', title='Changed upstream title',
                                  developer='Changed upstream studio', description='Changed upstream text')
        self.source.search.return_value = [candidate]
        buffer = io.BytesIO()
        Image.new('RGB', (120, 180), 'red').save(buffer, format='PNG')
        blob = buffer.getvalue()
        verified = CoverDecision(asset=CoverAsset('official', blob, image_preview(blob)), selected=0,
                                 source='steam', source_id='42', selection_reason='verified cover')
        with patch('services.agent.metadata.Catalog.choose_cover', new_callable=AsyncMock, return_value=verified) as choose:
            _, row = await self.scan(retry=True)
            choose.assert_awaited_once()
        self.assertEqual(Path(self.game.cover_path).read_bytes(), blob)
        self.assertEqual(row.data['cover_decision']['saved'], 0)
        self.assertEqual((self.game.name, self.game.description, self.game.developer, self.game.bg_path),
                         ('Edition', 'Existing text', 'Studio', 'bg.jpg'))
        self.assertEqual(self.calls['metadata'], calls)
        self.assertEqual((await self.scan())[0].job.calls, 0)

    async def test_upgrade_rechecks_only_the_missing_cover_before_its_old_cooldown(self):
        self.game.cover_path = None
        await self.session.commit()
        with patch('services.agent.game_scan.COVER_POLICY_VERSION', PREVIOUS_COVER_POLICY_VERSION), \
             patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock):
            runtime, previous = await self.scan()
        self.assertGreater(previous.data['scan_state']['cover']['retry_at'], time.time())
        metadata_calls = self.calls['metadata']
        old_background = previous.data['scan_state']['background']
        self.source.search.reset_mock()
        runtime, result = await self.scan()
        self.assertEqual(runtime.scan_counts['artwork_rechecks'], 1)
        self.source.search.assert_awaited_once_with('42')
        self.assertEqual(result.data['scan_state']['background'], old_background)
        self.assertEqual(self.calls['metadata'], metadata_calls)
        self.source.search.reset_mock()
        await self.scan()
        self.source.search.assert_not_awaited()

    async def test_cover_upgrade_preserves_current_cover_even_in_overwrite_mode(self):
        self.settings.update_mode = 'overwrite'
        self.source.search_best.return_value = None
        self.revision = await save_settings(self.session, self.settings)
        with patch('services.agent.game_scan.COVER_POLICY_VERSION', PREVIOUS_COVER_POLICY_VERSION):
            runtime, _ = await self.scan()
        state = GameScanState(runtime, self.game, self.config, [self.version])
        await state.load('unused')
        self.assertFalse(state.image_due('cover'))
        self.assertFalse(state.image_due('background'))

    async def test_rebuilt_game_uses_prior_catalog_identity_and_sha_not_old_local_id(self):
        self.game.steam_id = self.game.cover_path = None
        buf = io.BytesIO()
        Image.new('RGB', (150, 200), 'green').save(buf, format='PNG')
        content = buf.getvalue()
        work = self.source.search.return_value[0]
        work.cover_url = 'https://example.invalid/poster'
        asset = CoverAsset(work.cover_url, content, image_preview(content))
        old = AgentJob(kind='game', request={}, status='completed')
        self.session.add(old)
        await self.session.flush()
        self.session.add(AgentResult(job_id=old.id, key='8888', status='applied', fingerprint='historical', summary='已写入', data={
            'item_kind':'game', 'game_id':8888, 'source':'steam', 'name':work.title,
            'cover_decision':{'source_id':'42','saved':0,'selected':0,'saved_sha256':asset.preview.digest},
            'cover_checks':[{'cover':0,'sha256':asset.preview.digest,'identity_verified':True,'layout':'single_cover',
                             'identity':'match','basis':'visible_title','printed_titles':['Edition'],'matched_titles':['Edition'],
                             'language':'other','width':150,'height':200}]}))
        await self.session.commit()
        with patch('services.agent.covers.CoverChecker.load', new_callable=AsyncMock, return_value=asset) as fetch, \
             patch.object(CoverHistory, 'load', wraps=CoverHistory.load) as load_history:
            _, result = await self.scan()
            self.assertEqual(result.data['cover_decision']['saved_sha256'], asset.preview.digest)
            self.assertEqual(result.data['cover_checks'][0]['history_job'], old.id)
            self.assertEqual(self.game.steam_id, '42')
            self.assertEqual(Path(self.game.cover_path).read_bytes(), content)
            next_run, _ = await self.scan()
            self.assertEqual(next_run.job.calls, 0)
            fetch.assert_awaited_once()
            self.assertEqual(load_history.call_count, 1)

    async def test_unbound_game_retries_identification_and_names_the_missing_evidence(self):
        self.game.steam_id = self.game.cover_path = None
        self.source.search.return_value = []
        await self.session.commit()
        with patch('services.agent.game_jobs.scrape_single_game', new_callable=AsyncMock), \
             patch('services.agent.covers.CoverChecker.choose', new_callable=AsyncMock) as covers:
            for _ in range(2):
                runtime, record = await self.scan()
                self.assertGreater(runtime.job.calls, 0)
                self.assertEqual(record.status, 'validation_fallback')
                self.assertIn('未取得资料源候选', record.summary)
                self.assertIn('未进入封面选择', record.summary)
            covers.assert_not_awaited()

    async def test_parallel_tools_receive_all_replies_before_inspected_image(self):
        job = AgentJob(kind='game', request={})
        self.session.add(job)
        await self.session.commit()
        runtime = Runtime(self.session, job, self.settings, self.revision)
        tool = AsyncMock(return_value={'_images': ['image-preview']})

        async def turns(messages, tools):
            if len(messages) == 2:
                return {'role': 'assistant', 'content': '', 'calls': [
                    {'id': str(i), 'name': 'inspect', 'arguments': {}} for i in range(9)]}, 1
            self.assertEqual([m['role'] for m in messages[3:]], ['tool'] * 9 + ['user'])
            self.assertEqual([m['tool_call_id'] for m in messages[3:-1]], [str(i) for i in range(9)])
            return {'calls': [{'id': 'done', 'name': 'submit', 'arguments': {}}]}, 1

        with patch.object(ModelClient, 'turn', side_effect=turns):
            await runtime.reason('metadata', {}, {}, {'inspect': ({'name': 'inspect'}, tool)})
        self.assertEqual(tool.await_count, 8)
