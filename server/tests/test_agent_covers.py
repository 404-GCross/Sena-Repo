import io
import hashlib
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import httpx
from PIL import Image, ImageDraw
from sqlalchemy import select
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

import config
import database
from models.agent import AgentJob, AgentResult
from models.game import Game
from schemas.agent import AgentSettings
from services.agent.covers import CoverAsset, CoverChecker
from services.agent.cover_history import CoverHistory
from services.agent.images import image_preview
from services.agent.game_jobs import scrape_game
from services.agent.metadata import Catalog, select_metadata
from services.agent.providers import ModelError
from services.agent.runtime import AgentBudget, AgentStopped
from services.scraper.base import ScraperResult
from services.scraper.nextmoe import _parse_work
from services.scraper.orchestrator import (
    _apply_result,
    _reuse_existing_metadata,
    scrape_single_game,
)


def image_bytes(width, height, *, stacked=False, compress_level=6):
    image = Image.new("RGB", (width, height), "blue")
    if stacked:
        ImageDraw.Draw(image).rectangle((0, 0, width, height // 2), fill="red")
    output = io.BytesIO()
    image.save(output, format="PNG", compress_level=compress_level)
    return output.getvalue()


def assessments(*rows):
    return {
        "covers": [
            {
                "cover": index,
                "layout": layout,
                "language": language,
                "identity": "match",
                "basis": "visible_title",
                "visible_title": "Original Game",
                "reason": "Two independent panels"
                if layout == "stacked"
                else "Complete single composition",
            }
            for index, layout, language in rows
        ]
    }


class AgentCoverTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.config = config.Config(data_path=self.temp.name)
        self.runtime = SimpleNamespace(
            settings=AgentSettings(vision=True),
            check=AsyncMock(),
            reason=AsyncMock(),
        )
        self.checker = CoverChecker(self.config, self.runtime)
        self.target = {
            "titles": ["Original Game"],
            "ambiguous_titles": [],
            "source_id": "1",
        }
        self.payloads = {}
        self.requests = []

        def transport(request):
            self.requests.append(str(request.url))
            return httpx.Response(
                200,
                content=self.payloads[str(request.url)],
                headers={"content-type": "application/octet-stream"},
            )

        self.client = httpx.AsyncClient(transport=httpx.MockTransport(transport))
        self.checker.client = self.client
        item = patch(
            "services.agent.images._is_public_http_url",
            new_callable=AsyncMock,
            return_value=True,
        )
        item.start()
        self.addCleanup(item.stop)

    async def asyncTearDown(self):
        await self.checker.close()

    def candidate(self, name, width=600, height=900, **kwargs):
        url = f"https://covers.example/{name}"
        self.payloads[url] = image_bytes(width, height, **kwargs)
        return url

    async def choose(self, urls, metadata, preferred=None):
        return await self.checker.choose(urls, metadata, preferred, target=self.target)

    async def test_independent_read_must_confirm_title_without_dropping_edition(self):
        url = self.candidate('poster')
        first = assessments((0, 'single_cover', 'zh'))
        first['covers'][0]['visible_title'] = 'OriginaI Game'
        self.runtime.reason.side_effect = [first, assessments((0, 'single_cover', 'zh'))]
        decision = await self.choose([url], {})
        self.assertEqual(decision.asset.url, url)
        self.assertEqual(decision.checks[0]['first_titles'], ['OriginaI Game'])
        self.assertTrue(self.runtime.reason.await_args.args[1]['target']['independent_transcription'])
        for suffix in ('2', 'Remake', 'Collection'):
            first['covers'][0]['visible_title'] = 'Original Game ' + suffix
            self.runtime.reason.side_effect = [first]
            self.assertIsNone((await self.choose([url], {})).asset)

    async def test_tall_stacked_primary_is_rejected_and_single_poster_is_selected(self):
        stacked = self.candidate("primary", 800, 900, stacked=True)
        poster = self.candidate("poster")
        self.runtime.reason.return_value = assessments(
            (0, "stacked", "zh"), (1, "single_cover", "zh")
        )
        decision = await self.choose([stacked, poster], {}, preferred=0)
        self.assertEqual(decision.asset.url, poster)
        self.assertEqual(decision.asset.data, self.payloads[poster])
        self.assertEqual(decision.checks[0]["layout"], "stacked")
        self.assertEqual(self.runtime.reason.await_args.args[0], "cover_quality")
        self.assertEqual(len(self.runtime.reason.await_args.kwargs["images"]), 2)

    async def test_real_dimensions_override_upstream_portrait_metadata(self):
        landscape = self.candidate("landscape", 900, 600)
        poster = self.candidate("poster")
        self.runtime.reason.return_value = assessments((0, "single_cover", "zh"), (1, "single_cover", "other"))
        decision = await self.choose(
            [landscape, poster], {landscape: {"width": 600, "height": 900}}
        )
        self.assertEqual(decision.asset.url, poster)
        self.assertEqual(decision.checks[0]["width"], 900)
        self.assertEqual(
            self.runtime.reason.await_args.args[1]["covers"],
            [{"cover": 0, "width": 900, "height": 600, "official_for_target": False},
             {"cover": 1, "width": 600, "height": 900, "official_for_target": False}],
        )

    async def test_large_images_are_resized_for_inspection_but_original_bytes_are_kept(
        self,
    ):
        poster = self.candidate("large", 1000, 1600, compress_level=0)
        self.assertGreater(len(self.payloads[poster]), 2 * 1024 * 1024)
        self.runtime.reason.return_value = assessments((0, "single_cover", "zh"))
        decision = await self.choose([poster], {})
        self.assertEqual(decision.asset.preview.height, 1600)
        self.assertLess(len(decision.asset.preview.uri), len(decision.asset.data))
        self.assertEqual(decision.asset.data, self.payloads[poster])

    async def test_all_bad_layouts_and_uncertain_results_are_preserved_for_review(self):
        poster = self.candidate("candidate")
        for layout in ("stacked", "collage", "screenshot", "packaging", "unknown"):
            self.runtime.reason.return_value = assessments((0, layout, "zh"))
            decision = await self.choose([poster], {})
            self.assertIsNone(decision.asset)
            self.assertTrue(decision.reason)

    async def test_non_chinese_fallback_still_requires_verified_single_cover(self):
        poster = self.candidate("original")
        self.runtime.reason.return_value = assessments((0, "single_cover", "other"))
        for fallback in ("keep", "review", "original"):
            self.runtime.settings.cover_fallback = fallback
            decision = await self.choose([poster], {})
            self.assertEqual(decision.asset is not None, fallback == "original")
        self.runtime.reason.return_value = assessments((0, "stacked", "other"))
        self.assertIsNone((await self.choose([poster], {})).asset)

    async def test_language_and_resolution_preferences_apply_only_to_accepted_posters(
        self,
    ):
        urls = [
            self.candidate("small"),
            self.candidate("large", 800, 1200),
            self.candidate("collage", 1000, 1500),
        ]
        self.runtime.reason.return_value = assessments(
            (0, "single_cover", "zh"), (1, "single_cover", "zh"), (2, "collage", "zh")
        )
        self.assertEqual((await self.choose(urls, {}, preferred=2)).asset.url, urls[1])

    async def test_unknown_indexes_failed_models_and_disabled_vision_cannot_bypass_validation(
        self,
    ):
        poster = self.candidate("poster")
        self.runtime.reason.return_value = assessments((99, "single_cover", "zh"))
        self.assertIsNone((await self.choose([poster], {})).asset)
        for error in (ModelError("unavailable"), AgentBudget("budget exhausted")):
            self.runtime.reason.side_effect = error
            self.assertIsNone((await self.choose([poster], {})).asset)
        self.runtime.settings.vision = False
        self.runtime.reason.reset_mock()
        self.assertIsNone((await self.choose([poster], {})).asset)
        self.runtime.reason.assert_not_awaited()
        self.runtime.settings.vision = True
        self.runtime.check.side_effect = AgentStopped()
        with self.assertRaises(AgentStopped):
            await self.choose([poster], {})

    async def test_edition_and_recommendation_beat_a_larger_cross_listed_poster(self):
        official = self.candidate("original", 411, 560)
        shared = self.candidate("shared", 787, 1080, stacked=True)
        variant = self.candidate("other-design", 900, 1200, stacked=True)
        self.target.update(titles=["恋愛、借りちゃいました", "Original Game"])
        verdict = assessments(*[(i, "single_cover", "other") for i in range(3)])
        verdict["covers"][0]["visible_title"] = "ASa Project"
        verdict["covers"][1]["visible_title"] = "恋愛、借りちゃいました"
        self.runtime.reason.return_value = verdict
        found = await self.choose([shared, official, variant], {}, preferred=1)
        self.assertEqual(found.selected, 1)
        self.assertFalse(next(c for c in found.checks if c["cover"] == 0)["identity_verified"])
        self.assertEqual(
            found.asset.preview.digest,
            hashlib.sha256(self.payloads[official]).hexdigest(),
        )

    async def test_fandisc_needs_distinctive_title_or_trusted_edition_binding(self):
        url = self.candidate("cover")
        self.target.update(
            titles=["Series", "Series: Tsubaki & Chinatsu"], ambiguous_titles=["Series"]
        )
        verdict = assessments((0, "single_cover", "zh"))
        item = verdict["covers"][0]
        self.runtime.reason.return_value = verdict
        for title in ["Series", "Series: Emi & Hasumi", "ASa Project"]:
            item["visible_title"] = title
            self.assertIsNone((await self.choose([url], {})).asset)
        item["visible_title"] = "Series: Tsubaki & Chinatsu"
        self.assertIsNotNone((await self.choose([url], {})).asset)
        item.update(visible_title="", basis="official_asset")
        self.assertIsNone(
            (await self.choose([url], {url: {"official_work_id": "2"}})).asset
        )
        self.assertIsNotNone(
            (await self.choose([url], {url: {"official_work_id": "1"}})).asset
        )
        item["identity"] = "mismatch"
        self.assertIsNone(
            (await self.choose([url], {url: {"official_work_id": "1"}})).asset
        )

    async def test_clover_days_bilingual_logo_requires_complete_unambiguous_titles(self):
        url = self.candidate("clover")
        self.target["titles"] = ["幸运草的约定", "Clover Days"]
        verdict = assessments((0, "single_cover", "zh"))
        item = verdict["covers"][0]
        self.runtime.reason.return_value = verdict
        for main, others in [("幸运草的约定", ["Clover Day’s"]), ("Clover Day’s\n幸运草的约定", [])]:
            item.update(visible_title=main, other_titles=others)
            decision = await self.choose([url], {})
            self.assertEqual(decision.selected, 0)
            self.assertCountEqual(decision.checks[0]["matched_titles"], self.target["titles"])
        item.update(visible_title="幸运草的约定", other_titles=["Clover Day’s Plus"])
        self.assertIsNone((await self.choose([url], {})).asset)
        item.update(other_titles=[], edition="Plus")
        self.assertIsNone((await self.choose([url], {})).asset)

    async def test_to_you_accepts_printed_subtitle_without_repeated_acronym_expansion(self):
        self.target["titles"] = ["D.C. II ~Da Capo II~ To You - Side Episodes"]
        url = self.candidate("dc-side")
        verdict = assessments((0, "single_cover", "other"))
        item = verdict["covers"][0]
        item.update(visible_title="D.C.Ⅱ To You", subtitle="Side Episodes")
        self.runtime.reason.return_value = verdict
        self.assertEqual((await self.choose([url], {})).selected, 0)
        for title, subtitle in [("D.C.III To You", "Side Episodes"), ("D.C.II", ""), ("D.C.II To You", "Sakura Edition")]:
            item.update(visible_title=title, subtitle=subtitle)
            self.assertIsNone((await self.choose([url], {})).asset)

    async def test_repeated_edition_fields_and_old_single_field_transcripts(self):
        url = self.candidate('sana')
        self.target.update(titles=['Mashiroiro Symphony HD -Sana Edition-'])
        verdict = assessments((0, 'single_cover', 'other'))
        item = verdict['covers'][0]
        self.runtime.reason.return_value = verdict
        item.update(visible_title='Mashiroiro Symphony HD SANA EDITION', edition='SANA EDITION')
        structured = await self.choose([url], {})
        self.assertEqual(structured.selected, 0)
        self.assertEqual(structured.checks[0]['edition'], 'SANA EDITION')
        self.assertEqual(structured.checks[0]['visible_title'], item['visible_title'])
        item.update(visible_title='Mashiroiro Symphony HD SANA EDITION SANA EDITION', edition='')
        self.assertEqual((await self.choose([url], {})).selected, 0)
        for text in ['Mashiroiro Symphony HD', 'Mashiroiro Symphony HD SANA EDITION Extended Edition']:
            item['visible_title'] = text
            self.assertIsNone((await self.choose([url], {})).asset)

    async def test_parallel_subtitle_must_be_fully_attested_and_original_edition_preserved(self):
        self.target.update(titles=['缘之空', 'In Solitude', 'Where We Are Least Alone.'], edition_titles=['缘之空'])
        url = self.candidate('yosuga')
        verdict = assessments((0, 'single_cover', 'zh'))
        item = verdict['covers'][0]
        self.runtime.reason.return_value = verdict
        item.update(visible_title='缘之空', subtitle='In solitude, where we are least alone.')
        decision = await self.choose([url], {})
        self.assertEqual(decision.selected, 0)
        self.assertEqual(decision.checks[0]['matched_titles'], self.target['titles'])
        item['subtitle'] += ' Extended Edition'
        self.assertIsNone((await self.choose([url], {})).asset)
        self.target.update(titles=['WHITE ALBUM 2', 'WHITE ALBUM 2 Extended Edition'], edition_titles=['WHITE ALBUM 2'])
        item.update(visible_title='WHITE ALBUM 2', subtitle='', edition='Extended Edition')
        self.assertIsNone((await self.choose([url], {url: {'official_work_id': '1'}})).asset)
        self.target.update(titles=['Series', 'Series FD'], edition_titles=['Series FD'])
        item.update(visible_title='Series', edition='')
        self.assertIsNone((await self.choose([url], {})).asset)

    async def test_full_edition_in_either_language_can_confirm_a_nonconflicting_series_logo(self):
        url = self.candidate('fine-days')
        official = ['見上げてごらん、夜空の星を FINE DAYS', 'A Sky Full of Stars: FINE DAYS']
        self.target.update(titles=official, edition_titles=official)
        reply = assessments((0, 'single_cover', 'other'))
        self.runtime.reason.return_value = reply
        item = reply['covers'][0]
        for main, other in [(official[0], 'A Sky Full of Stars'), ('A Sky Full of Stars', official[0])]:
            item.update(visible_title=main, other_titles=[other])
            pick = await self.choose([url], {})
            self.assertEqual(pick.selected, 0)
            self.assertEqual(pick.checks[0]['edition_lines'], [official[0]])
            self.assertEqual(pick.checks[0]['series_lines'], ['A Sky Full of Stars'])
        for main, other in [(official[0], 'A Sky Full of Stars 2'), (official[0], 'Unexplained text'),
                            ('A Sky Full of Stars', ''), (official[0], '1+2 Full HD Remaster')]:
            item.update(visible_title=main, other_titles=[other] if other else [])
            self.assertIsNone((await self.choose([url], {})).asset)
        self.assertTrue((await self.choose([url], {})).checks[0]['edition_conflict'])

    async def test_history_restores_real_bytes_and_conflicts_get_one_separate_review(self):
        a = self.candidate('saved')
        b = self.candidate('disputed', 400, 600)
        c = self.candidate('new', 410, 615)
        saved = await self.checker.load(a)
        disputed = await self.checker.load(b)
        history = CoverHistory()
        for asset in [saved, disputed]:
            sha = asset.preview.digest
            record = dict(assessments((3, 'single_cover', 'other'))['covers'][0], sha256=sha,
                          printed_titles=['Original Game'], matched_titles=['Original Game'], identity_verified=True,
                          width=asset.preview.width, height=asset.preview.height)
            history.observe(238, 'steam', 'Original Game', {'source_id': '1', 'saved': 3, 'saved_sha256': sha}, [record])
        history.observe(245, 'steam', 'Original Game', {'source_id': '1', 'saved': None},
                        [{'sha256': disputed.preview.digest, 'identity':'mismatch'}])
        self.target.update(source='steam', saved_ids={'steam_id': '1'})
        self.checker.history = history
        self.runtime.reason.side_effect = [assessments((1, 'single_cover', 'zh')), assessments((2, 'collage', 'zh'))]
        pick = await self.choose([a,b,c], {})
        self.assertEqual(pick.asset.data, self.payloads[a])
        self.assertTrue(pick.checks[0]['history_reused'])
        self.assertEqual(pick.checks[1]['conflict_job'], 245)
        self.assertIn('冲突', pick.checks[1]['rejection'])
        self.assertEqual([len(call.kwargs['images']) for call in self.runtime.reason.await_args_list], [1, 1])
        self.runtime.settings.cover_fallback = 'keep'
        self.assertIsNone((await self.choose([a], {})).asset)
        self.assertEqual(self.runtime.reason.await_count, 2)

    async def test_legacy_or_changed_binding_requires_a_new_read_and_another_id_has_no_hit(self):
        url = self.candidate('old')
        asset = await self.checker.load(url)
        sha = asset.preview.digest
        record = dict(assessments((0, 'single_cover', 'zh'))['covers'][0], sha256=sha, width=600,
                      height=900, identity_verified=True)
        decision = {'source_id': '1', 'saved': 0, 'saved_sha256': sha}
        history = CoverHistory()
        self.target.update(source='steam', saved_ids={'vndb_id':'v11'})
        self.checker.history = history
        self.runtime.reason.return_value = assessments((0, 'single_cover', 'zh'))
        history.observe(100,'steam','Original Game',decision,[record])
        outcome = await self.choose([url], {})
        self.assertIn('转录', outcome.checks[0]['history_review'])
        self.assertEqual(outcome.selected, 0)
        decision['bindings'] = {'vndb_id': '22'}
        record.update(matched_titles=['Original Game'], printed_titles=['Original Game'])
        history.observe(110,'steam','Original Game',decision,[record])
        outcome = await self.choose([url], {})
        self.assertIn('绑定', outcome.checks[0]['history_review'])
        self.target.update(source_id='2')
        outcome = await self.choose([url], {})
        self.assertNotIn('history_job', outcome.checks[0])
        self.assertEqual(self.runtime.reason.await_count, 3)

    def test_nextmoe_provides_original_and_authored_localized_titles_for_cover_verification(self):
        result = _parse_work({'id': '10', 'display_name': 'パルフェリメイク', 'latin': 'Parfait Remake',
                              'localized': {'zh': '帕露菲重制版', 'en': {'value': 'Invented', 'is_machine': True}}})
        self.assertEqual(result.cover_titles, ['パルフェリメイク', 'Parfait Remake', '帕露菲重制版'])

    async def test_corroborate_original_transcription_without_sending_the_image_twice(self):
        primary = ScraperResult(title='帕露菲重制版', source_name='nextmoe', source_id='10', cover_url=self.candidate('primary'))
        alternate = ScraperResult(title='帕露菲重制版', source_name='bangumi', source_id='11', cover_titles=['パルフェリメイク'])
        scraper = SimpleNamespace(source_name='bangumi', search=AsyncMock(return_value=[alternate]), close=AsyncMock())
        with patch('services.agent.metadata._build_scrapers', return_value=[scraper]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.cover_checker = self.checker
        catalog.selection = SimpleNamespace(cover=None)
        ids = {'nextmoe_id': '10', 'bangumi_id': '11'}
        verdict = assessments((0, 'single_cover', 'other'))
        verdict['covers'][0]['visible_title'] = 'パルフェ Remake'
        self.runtime.reason.return_value = verdict
        pick = await catalog.choose_cover(primary, {'saved_ids': ids})
        self.assertEqual(pick.asset.url, primary.cover_url)
        self.assertEqual(pick.checks[0]['title_evidence_id'], '11')
        self.runtime.reason.assert_awaited_once()
        scraper.search.assert_awaited_once_with('11')
        # A base game and a special edition can have the same series label in a catalog.
        primary.cover_titles = [primary.title]
        primary.title += ' SANA EDITION'
        self.assertIsNone((await catalog.choose_cover(primary, {'saved_ids': ids})).asset)
        await catalog.close()

    async def test_yun2_prefers_verified_landscape_over_wrong_portrait_and_screenshot(self):
        self.target["titles"] = ["D.C. II ~Featuring Yun2!~"]
        urls = [self.candidate("wrong"), self.candidate("scene", 900, 600), self.candidate("yun2", 450, 338)]
        verdict = assessments((0, "single_cover", "zh"), (1, "screenshot", "zh"), (2, "single_cover", "other"))
        for item, title in zip(verdict["covers"], ["D.C.III Featuring Yun!", "D.C.II Featuring Yun2!", "D.C. II Featuring Yun2!"]):
            item["visible_title"] = title
        self.runtime.reason.return_value = verdict
        decision = await self.choose(urls, {}, preferred=0)
        self.assertEqual(decision.selected, 2)
        self.assertEqual(decision.asset.data, self.payloads[urls[2]])
        self.assertIn("横版", decision.selection_reason)
        self.runtime.settings.cover_fallback = "keep"
        self.assertIsNone((await self.choose(urls, {})).asset)

    def test_portrait_first_source_does_not_hide_all_landscapes(self):
        portraits = [f"portrait-{i}" for i in range(12)]
        work = ScraperResult(cover_urls=portraits, cover_metadata={"wide": {"width": 450, "height": 338}})
        self.assertEqual(Catalog.covers(work), [*portraits, "wide"])

    async def test_bound_vndb_portrait_beats_primary_landscape_without_replacing_metadata(self):
        primary = ScraperResult(title="初恋时间胶囊", cover_titles=["初恋タイムカプセル"], source_name="nextmoe", source_id="1248",
                                cover_url=self.candidate("wide", 900, 600))
        alt = ScraperResult(title="初恋タイムカプセル", source_name="vndb_kana", source_id="v4065",
                            cover_url=self.candidate("same-wide", 900, 600), cover_urls=[self.candidate("vertical", 341, 496)])
        scraper = SimpleNamespace(source_name="vndb_kana", search=AsyncMock(return_value=[alt]), close=AsyncMock())
        with patch("services.agent.metadata._build_scrapers", return_value=[scraper]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.cover_checker = self.checker
        catalog.results = [primary]
        ids = {"nextmoe_id": "1248", "vndb_id": "v4065"}
        pick = {"candidate": 0, "cover": 0, "evidence": "Matched stored work ID"}
        wide, portrait = assessments((0, "single_cover", "zh")), assessments((1, "single_cover", "other"))
        wide["covers"][0]["visible_title"] = primary.title
        portrait["covers"][0]["visible_title"] = alt.title
        self.runtime.reason.side_effect = [pick, wide, portrait]
        result, _ = await select_metadata(self.runtime, catalog, {"saved_ids": ids})
        scraper.search.assert_awaited_once_with("v4065")
        self.assertEqual((result.source_name, result.title), ("nextmoe", primary.title))
        self.assertEqual(result.cover_url, alt.cover_urls[0])
        self.assertEqual(catalog.cover_decision.source_id, "v4065")
        self.assertEqual(len(self.runtime.reason.await_args.kwargs["images"]), 1)
        self.assertEqual([(c["source_id"], c["cover"]) for c in catalog.cover_checks], [("1248", 0), ("v4065", 0), ("v4065", 1)])
        alt.external_ids = {"nextmoe": "999"}
        self.runtime.reason.side_effect = [pick, wide]
        result, _ = await select_metadata(self.runtime, catalog, {"saved_ids": ids})
        self.assertEqual(result.cover_url, primary.cover_url)
        await catalog.close()

    async def test_saved_edition_id_conflict_blocks_even_a_recommended_cover(self):
        with patch("services.agent.metadata._build_scrapers", return_value=[]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.results = [
            ScraperResult(
                title="Original Game",
                source_name="nextmoe",
                source_id="878",
                cover_url=self.candidate("wrong"),
            )
        ]
        self.runtime.reason.return_value = {
            "candidate": 0,
            "cover": 0,
            "evidence": "Similar title",
        }
        result, _ = await select_metadata(
            self.runtime, catalog, {"saved_ids": {"nextmoe_id": "122"}}
        )
        self.assertEqual(result.cover_url, "")
        self.assertIn("ID 冲突", catalog.cover_review)
        self.assertEqual(self.runtime.reason.await_count, 1)
        await catalog.close()

    async def test_missing_primary_record_still_checks_an_enabled_bound_source_but_not_conflicting_ids(self):
        alternate = ScraperResult(title='Edition 2', source_name='steam', source_id='20', cover_url=self.candidate('alt'))
        steam = SimpleNamespace(source_name='steam', search=AsyncMock(return_value=[alternate]), close=AsyncMock())
        primary = SimpleNamespace(source_name='nextmoe', search=AsyncMock(return_value=[]), close=AsyncMock())
        with patch('services.agent.metadata._build_scrapers', return_value=[primary, steam]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.cover_checker = self.checker
        ids = {'nextmoe_id': '10', 'steam_id': '20', 'bangumi_id': '30'}
        work = await catalog.bound_artwork('nextmoe', ids, cover_title='Edition 2')
        verdict = assessments((0, 'single_cover', 'other'))
        verdict['covers'][0]['visible_title'] = 'Edition 2'
        self.runtime.reason.return_value = verdict
        pick = await catalog.choose_cover(work, {'saved_ids': ids})
        self.assertEqual((pick.source_id, pick.asset.url), ('20', alternate.cover_url))
        self.assertTrue(any(c['source'] == 'bangumi' and '未启用' in c['reason'] for c in catalog.cover_checks))
        primary.search.return_value = [ScraperResult(title='Edition 1', source_name='nextmoe', source_id='10', external_ids={'steam': '21'})]
        self.assertIsNone(await catalog.bound_artwork('nextmoe', ids, cover_title='Edition 2'))
        self.assertIn('steam', catalog.artwork_conflict)
        steam.search.assert_awaited_once_with('20')
        await catalog.close()

    async def test_first_scan_uses_selected_source_refs_before_saving_metadata(self):
        primary = ScraperResult(title='Game: Route B', source_name='nextmoe', source_id='10',
                                external_ids={'steam': '20', 'vndb': 'v123'})
        alternate = ScraperResult(title=primary.title, source_name='steam', source_id='20',
                                  external_ids={'nextmoe': '10'}, cover_url=self.candidate('bound'))
        steam = SimpleNamespace(source_name='steam', search=AsyncMock(return_value=[alternate]), close=AsyncMock())
        with patch('services.agent.metadata._build_scrapers', return_value=[steam]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.cover_checker = self.checker
        catalog.selection = SimpleNamespace(cover=None)
        verdict = assessments((0, 'single_cover', 'zh'))
        verdict['covers'][0]['visible_title'] = primary.title
        self.runtime.reason.return_value = verdict
        stored = {'steam_id': None}
        found = await catalog.choose_cover(primary, {'saved_ids': stored})
        self.assertEqual((found.source, found.asset.url), ('steam', alternate.cover_url))
        self.assertEqual(stored, {'steam_id': None})
        self.assertTrue(any('未启用' in c['reason'] and c['source']=='vndb' for c in catalog.cover_checks))
        steam.search.assert_awaited_once_with('20')
        self.runtime.reason.reset_mock()
        alternate.title = 'Game: Route A'
        self.assertIsNone((await catalog.choose_cover(primary, {})).asset)
        self.runtime.reason.assert_not_awaited()
        alternate.title = primary.title
        alternate.external_ids = {'nextmoe': '99'}
        self.assertIsNone((await catalog.choose_cover(primary, {})).asset)
        self.runtime.reason.assert_not_awaited()
        previous = steam.search.await_count
        self.assertIsNone((await catalog.choose_cover(primary, {'saved_ids': {'steam_id':'999'}})).asset)
        self.assertEqual(steam.search.await_count, previous)
        await catalog.close()

    async def test_selection_is_checked_even_if_model_did_not_inspect_the_cover(self):
        bad = self.candidate("bad", 800, 900, stacked=True)
        other_work = self.candidate("other-work")
        with patch("services.agent.metadata._build_scrapers", return_value=[]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.cover_checker = self.checker
        catalog.results = [
            ScraperResult(title="One", source_id="1", cover_url=bad),
            ScraperResult(title="Other", source_id="2", cover_url=other_work),
        ]
        self.runtime.reason.side_effect = [
            {"candidate": 0, "cover": 0, "evidence": "Same title"},
            assessments((0, "stacked", "zh")),
        ]
        result, _ = await select_metadata(self.runtime, catalog, {})
        self.assertEqual(result.cover_url, "")
        self.assertIsNone(catalog.cover_data)
        self.assertTrue(catalog.cover_review)
        self.assertNotIn(other_work, self.requests)

    async def test_fill_missing_keeps_existing_cover_without_spending_vision_calls(
        self,
    ):
        with patch("services.agent.metadata._build_scrapers", return_value=[]):
            catalog = Catalog(self.config, None, self.runtime)
        catalog.results = [
            ScraperResult(title="Game", cover_url=self.candidate("unused"))
        ]
        self.runtime.reason.return_value = {
            "candidate": 0,
            "cover": 0,
            "evidence": "Same title",
        }
        result, _ = await select_metadata(
            self.runtime, catalog, {"replace_cover": False}
        )
        self.assertEqual(result.cover_url, "")
        self.assertEqual(self.runtime.reason.await_count, 1)
        self.assertEqual(self.requests, [])
        await catalog.close()


class AgentCoverApplyTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.config = config.Config(data_path=self.temp.name)
        self.engine = create_async_engine(self.config.database_url)
        self.sessions = async_sessionmaker(self.engine, expire_on_commit=False)
        for target, name, value in [
            (database, "_engine", self.engine),
            (config, "_cached_config", self.config),
        ]:
            item = patch.object(target, name, value)
            item.start()
            self.addCleanup(item.stop)
        await database.create_tables()
        self.session = self.sessions()
        self.game = Game(
            name="Game",
            root_id=0,
            folder_path="/virtual/game",
            developer="Studio",
            description="Description",
        )
        self.session.add(self.game)
        await self.session.commit()
        self.client = httpx.AsyncClient(
            transport=httpx.MockTransport(lambda _: httpx.Response(500))
        )

    async def asyncTearDown(self):
        await self.client.aclose()
        await self.session.close()
        await self.engine.dispose()

    async def test_record_distinguishes_recommendation_validation_and_successful_write(
        self,
    ):
        candidate = ScraperResult(
            title="中文名",
            cover_titles=["Japanese Edition"],
            source_id="122",
            source_name="nextmoe",
            cover_url="shared",
            cover_urls=["poster"],
        )
        related = ScraperResult(
            title="Other Edition",
            source_id="878",
            source_name="nextmoe",
            cover_url="shared",
        )
        source = SimpleNamespace(
            source_name="nextmoe",
            search=AsyncMock(return_value=[candidate, related]),
            search_best=AsyncMock(return_value=None),
            close=AsyncMock(),
        )
        good = image_bytes(411, 560)

        async def asset(url):
            data = good if url == "poster" else image_bytes(787, 1080)
            return CoverAsset(url, data, image_preview(data))

        async def reason(skill, ctx, schema, tools=None, **kwargs):
            if skill == "metadata":
                await tools["search"][1]({"query": "Game"})
                return {"candidate": 0, "cover": 0, "evidence": "Matched source record"}
            self.assertEqual(ctx["target"]["source_id"], "122")
            self.assertIn("Japanese Edition", ctx["target"]["titles"])
            self.assertEqual(ctx["target"]["cross_listed_covers"], [0])
            verdict = assessments(
                (0, "single_cover", "zh"), (1, "single_cover", "other")
            )
            verdict["covers"][0].update(
                identity="unknown", basis="none", visible_title=""
            )
            verdict["covers"][1]["visible_title"] = "Japanese Edition"
            return verdict

        job = AgentJob(kind="scrape", request={"retry": True})
        self.session.add(job)
        await self.session.commit()
        runtime = SimpleNamespace(
            session=self.session,
            job=job,
            check=AsyncMock(),
            reason=reason,
            settings=AgentSettings(vision=True, update_mode="overwrite"),
        )
        with (
            patch("services.agent.metadata._build_scrapers", return_value=[source]),
            patch.object(CoverChecker, "load", side_effect=asset),
        ):
            with patch(
                "services.scraper.orchestrator._save_verified_image",
                side_effect=OSError("unwritable"),
            ):
                await scrape_game(runtime, self.game, self.client)
            await scrape_game(runtime, self.game, self.client)
        first, second = (
            await self.session.scalars(select(AgentResult).order_by(AgentResult.id))
        ).all()
        self.assertEqual(first.status, "partial")
        self.assertIsNone(first.data["cover_decision"]["saved_sha256"])
        self.assertIsNone(first.data["cover_decision"]["saved"])
        self.assertEqual(second.status, "applied")
        audit = second.data["cover_decision"]
        self.assertEqual(
            (audit["recommended"], audit["selected"], audit["saved"]), (0, 1, 1)
        )
        self.assertEqual(
            audit["saved_sha256"],
            hashlib.sha256(Path(self.game.cover_path).read_bytes()).hexdigest(),
        )
        self.assertEqual(Path(self.game.cover_path).read_bytes(), good)

    async def test_apply_saves_the_verified_bytes_without_downloading_a_different_image(
        self,
    ):
        data = image_bytes(600, 900)
        with patch(
            "services.scraper.orchestrator._download_cover", new_callable=AsyncMock
        ) as download:
            await _apply_result(
                ScraperResult(cover_url="https://covers.example/mutable"),
                "steam",
                self.game,
                self.client,
                self.config.covers_path,
                self.session,
                self.config,
                "overwrite",
                cover_data=data,
            )
            await self.session.commit()
            download.assert_not_awaited()
        self.assertEqual(Path(self.game.cover_path).read_bytes(), data)

    async def test_regular_fallback_cannot_restore_an_unverified_cover(self):
        source = SimpleNamespace(
            source_name="steam",
            search_best=AsyncMock(
                return_value=ScraperResult(
                    source_name="steam",
                    cover_url="https://covers.example/stacked",
                    description="Fallback description",
                )
            ),
        )
        with patch(
            "services.scraper.orchestrator._download_cover", new_callable=AsyncMock
        ) as download:
            await scrape_single_game(
                self.game,
                [source],
                self.client,
                self.config.covers_path,
                self.session,
                self.config,
                "missing",
                allow_cover=False,
            )
            download.assert_not_awaited()
        self.assertIsNone(self.game.cover_path)

    async def test_cached_local_cover_reuse_also_respects_the_guard(self):
        path = self.config.covers_path / "existing.png"
        path.write_bytes(image_bytes(800, 900, stacked=True))
        other = Game(
            name=self.game.name,
            root_id=0,
            folder_path="/virtual/other",
            cover_path=str(path),
        )
        self.session.add(other)
        await self.session.commit()
        await _reuse_existing_metadata(
            self.session,
            self.game,
            self.config.covers_path,
            self.config,
            "missing",
            allow_cover=False,
        )
        self.assertIsNone(self.game.cover_path)
        self.assertFalse(
            (self.config.covers_path / f"{self.game.id}_reused.png").exists()
        )

    async def test_agent_failure_passes_the_cover_guard_to_fallback(self):
        job = AgentJob(kind="scrape", request={})
        self.session.add(job)
        await self.session.commit()
        runtime = SimpleNamespace(
            session=self.session,
            job=job,
            settings=AgentSettings(portrait=True),
            check=AsyncMock(),
        )
        with (
            patch("services.agent.metadata._build_scrapers", return_value=[]),
            patch(
                "services.agent.game_jobs.select_metadata",
                side_effect=ModelError("Unavailable"),
            ),
            patch(
                "services.agent.game_jobs.scrape_single_game", new_callable=AsyncMock
            ) as fallback,
        ):
            await scrape_game(runtime, self.game, self.client)
            self.assertFalse(fallback.await_args.kwargs["allow_cover"])
        self.assertIsNone(self.game.cover_path)
        self.assertEqual(
            (await self.session.execute(select(AgentResult.status))).scalar_one(),
            "model_fallback",
        )

    async def test_failed_cover_validation_is_retryable_and_fallback_does_not_replace_it(
        self,
    ):
        job = AgentJob(kind="scrape", request={})
        self.session.add(job)
        await self.session.commit()
        runtime = SimpleNamespace(
            session=self.session,
            job=job,
            settings=AgentSettings(portrait=True, vision=True),
            check=AsyncMock(),
        )
        result = ScraperResult(
            title=self.game.name,
            source_name="steam",
            cover_url="https://covers.example/stacked",
        )
        source = SimpleNamespace(
            source_name="steam",
            search_best=AsyncMock(return_value=result),
            close=AsyncMock(),
        )

        async def metadata(runtime, catalog, context):
            catalog.selection = SimpleNamespace(platforms={})
            catalog.cover_review = "拼接图未通过校验，保留现有封面"
            return result, "Verified identity"

        with (
            patch("services.agent.metadata._build_scrapers", return_value=[source]),
            patch(
                "services.agent.game_jobs.select_metadata", side_effect=metadata
            ) as select_metadata,
            patch(
                "services.scraper.orchestrator._download_cover", new_callable=AsyncMock
            ) as download,
        ):
            await scrape_game(runtime, self.game, self.client)
            await scrape_game(runtime, self.game, self.client)
            self.assertEqual(select_metadata.await_count, 2)
            download.assert_not_awaited()
        self.assertIsNone(self.game.cover_path)
        self.assertEqual(
            list((await self.session.execute(select(AgentResult.status))).scalars()),
            ["partial", "partial"],
        )
