import asyncio
import io
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch

import httpx
from fastapi import FastAPI
from PIL import Image
from sqlalchemy import select, text, update
from sqlalchemy.ext.asyncio import async_sessionmaker, create_async_engine

import config
import database
from api import auth, games, roots, scraper
from models.game import Game, GameTag, GameVersion
from models.root_directory import RootDirectory
from models.scrape_job import JobStatus, ScrapeItem, ScrapeJob
from models.tag import Tag
from models.user import User
from services.oauth_tokens import OAuthTokenError
from services.root_scan import scan_state
from services.scraper import orchestrator as regular
from services.scraper.bangumi import BGM_MAIN, BGM_MIRROR, BangumiScraper
from services.scraper.base import ScrapedTag, ScraperResult, pick_best_scraper_result
from services.scraper.matching import Outcome
from services.scraper.media import choose_images
from services.scraper.nextmoe import NextMoeScraper, _external_ids
from services.scraper.steam import SteamScraper
from services.scraper.vndb_kana import VndbKanaScraper


def png(width=120, height=180):
    buf = io.BytesIO()
    Image.new("RGB", (width, height), "green").save(buf, "PNG")
    return buf.getvalue()


def source(name, result):
    fn = AsyncMock(side_effect=result) if callable(result) else AsyncMock(return_value=result)
    return SimpleNamespace(source_name=name, search_best=fn, close=AsyncMock())


class RegularScrape(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.cfg = config.Config(data_path=tmp.name)
        self.cfg.scrapers.enabled_scrapers = ["steam"]
        self.engine = create_async_engine(self.cfg.database_url)
        self.addAsyncCleanup(self.engine.dispose)
        self.sessions = async_sessionmaker(self.engine, expire_on_commit=False)
        for obj, attr, val in [
            (database, "_session_factory", self.sessions),
            (database, "_engine", self.engine),
            (config, "_cached_config", self.cfg),
        ]:
            p = patch.object(obj, attr, val)
            p.start()
            self.addCleanup(p.stop)
        async with self.engine.begin() as db:
            await db.run_sync(database.Base.metadata.create_all)
        self.session = self.sessions()
        self.addAsyncCleanup(self.session.close)
        self.session.add_all(
            [RootDirectory(id=i, path=str(i), enable_batch_scrape=i != 3) for i in (1, 2, 3)]
        )
        await self.session.commit()
        self.user = User(id=1, role="admin", status="active")
        self.app = FastAPI()
        self.app.include_router(scraper.router)
        self.app.include_router(roots.router)
        self.app.dependency_overrides[auth.get_current_user] = lambda: self.user
        self.client = httpx.AsyncClient(
            transport=httpx.ASGITransport(app=self.app), base_url="https://fixture"
        )
        self.addAsyncCleanup(self.client.aclose)

    def game(self, ident=1, name="Game", root=1, **kwargs):
        game = Game(id=ident, name=name, root_id=root, folder_path=f"/{root}/{ident}", **kwargs)
        self.session.add(game)
        return game

    async def batch(self, *sources, mode="metadata", ids=None, roots=None):
        job = ScrapeJob()
        self.session.add(job)
        await self.session.commit()
        key = job.id
        with patch.object(regular, "_build_scrapers", return_value=list(sources)):
            stats = await regular.run_batch_scrape(
                self.cfg, ids, self.session, job, mode=mode, root_ids=roots
            )
        items = await self.session.scalars(select(ScrapeItem).where(ScrapeItem.job_id == key))
        return key, stats, {i.game_id: i for i in items}

    async def test_same_name_never_copies_ids_or_reassigns_versions(self):
        self.game(1, nextmoe_id="12", steam_id="123", developer="Studio", description="Other")
        target = self.game(2, root=2)
        for i in (1, 2):
            self.session.add(
                GameVersion(id=i, game_id=i, filename="Game.zip", platform="PC", file_path=f"/{i}/Game.zip")
            )
        _, stats, items = await self.batch(source("steam", None), ids=[2])
        self.assertEqual((stats["total"], items[2].status), (1, "unmatched"))
        await self.session.refresh(target)
        self.assertFalse(
            any([target.nextmoe_id, target.steam_id, target.is_deleted, target.description, target.developer])
        )
        self.assertEqual(
            (await self.session.execute(select(GameVersion.id, GameVersion.game_id))).all(), [(1, 1), (2, 2)]
        )

    async def test_conflicts_and_shared_release_are_not_applied(self):
        target = self.game(1, nextmoe_id="12", steam_id="123", description="Original")
        for src, ident, external in [("steam", "22", {}), ("nextmoe", "12", {"steam": "44"})]:
            lookup = source(
                src, ScraperResult(title="Game", source_id=ident, external_ids=external, description="Bad")
            )
            _, _, items = await self.batch(lookup, mode="overwrite")
            self.assertEqual(lookup.search_best.await_args.args[0], getattr(target, f"{src}_id"))
            self.assertEqual(items[1].status, "review")
        self.game(2, "Game FD", nextmoe_id="13", steam_id="123")
        _, _, items = await self.batch(
            source("steam", ScraperResult(title="Game", source_id="123", description="Bad")),
            ids=[1],
            mode="overwrite",
        )
        self.assertEqual(items[1].status, "review")
        await self.session.refresh(target)
        self.assertEqual((target.description, target.steam_id, target.nextmoe_id), ("Original", "123", "12"))

    async def test_concurrent_changes_stop_writes_and_remove_staged_files(self):
        self.game(2, root=2)
        self.game(1, description="Before")
        self.session.add(
            GameVersion(id=1, game_id=1, filename="Game.zip", file_path="/Game.zip", platform="PC")
        )
        for stmt in [
            update(Game).where(Game.id == 1).values(metadata_locked=True, description="By hand"),
            update(Game).where(Game.id == 1).values(description="By hand"),
            update(GameVersion).values(game_id=2),
            update(RootDirectory).where(RootDirectory.id == 1).values(enable_batch_scrape=False),
            update(Game).where(Game.id == 1).values(is_deleted=True, merged_into_id=2),
        ]:
            await self.session.execute(update(Game).where(Game.id == 1).values(metadata_locked=False))
            await self.session.execute(
                update(RootDirectory).where(RootDirectory.id == 1).values(enable_batch_scrape=True)
            )

            async def edit(*args, **kwargs):
                async with self.sessions.begin() as other:
                    await other.execute(stmt)
                return ScraperResult(title="Game", source_id="7", description="Remote")

            with patch.object(regular, "choose_images", AsyncMock(return_value={"cover_path": png()})):
                _, _, items = await self.batch(source("steam", edit), ids=[1], mode="overwrite")
            self.assertEqual(items[1].status, "skipped")
            target = await self.session.get(Game, 1, populate_existing=True)
            self.assertEqual((target.description, target.cover_path), ("By hand", None))
            self.assertFalse(list(self.cfg.covers_path.iterdir()))

    async def test_manual_tags_and_other_sources_survive_batch_and_editor(self):
        game = self.game()
        for i, name in enumerate(["user", "steam", "bangumi"], 1):
            self.session.add(Tag(name=name, id=i))
            self.session.add(GameTag(game_id=1, tag_id=i, source=name))

        async def tags():
            return dict((await self.session.execute(select(Tag.name, GameTag.source).join(GameTag))).all())

        row = ScraperResult(title="Game", source_id="7")
        await self.batch(source("steam", row), mode="overwrite")
        self.assertEqual(len(await tags()), 3)
        row.tags = [ScrapedTag("user"), ScrapedTag("New")]
        await self.batch(source("steam", row), mode="overwrite")
        self.assertEqual(await tags(), {"user": "user", "bangumi": "bangumi", "New": "steam"})
        await games._replace_game_tags(self.session, game, [], "steam")
        await games._replace_game_tags(self.session, game, ["Edit"], "steam")
        await self.session.commit()
        self.assertEqual(await tags(), {"user": "user", "bangumi": "bangumi", "Edit": "steam"})

    async def test_selection_modes_locked_and_disabled_roots(self):
        path = self.cfg.covers_path / "cover.png"
        path.write_bytes(png())
        self.game(1, cover_path=str(path), developer="Studio", release_date="2025")
        self.game(2, description="Saved", developer="Studio", root=2)
        self.game(3, root=3)
        self.game(4, metadata_locked=True)
        row = ScraperResult(title="Game", source_id="7", description="Found", release_date="2025")
        lookup = source("steam", row)
        _, _, items = await self.batch(lookup, roots=[1, 3], mode="missing")
        self.assertEqual(set(items), {1, 4})
        self.assertEqual((items[1].status, items[4].status), ("partial", "skipped"))
        lookup.search_best.assert_awaited_once()
        _, _, items = await self.batch(lookup, ids=[2, 3])
        self.assertEqual(set(items), {2})
        self.assertEqual(items[2].status, "success")
        self.assertEqual((await self.session.get(Game, 2)).description, "Saved")
        self.assertEqual((await self.session.get(Game, 2)).release_date, "2025")
        _, _, items = await self.batch(lookup, ids=[2])
        self.assertEqual(items[2].status, "unchanged")

    async def test_rollback_isolates_database_failure_and_does_not_use_expired_rows(self):
        self.game(1, "Game")
        self.game(2, "Broken")
        await self.session.execute(
            text(
                "CREATE TRIGGER reject_write BEFORE UPDATE OF description ON games "
                "WHEN NEW.id = 2 BEGIN SELECT RAISE(ABORT, 'private data'); END"
            )
        )

        async def lookup(query, *args, **kwargs):
            return ScraperResult(title=query, source_id="70", description="Saved")

        key, stats, items = await self.batch(source("steam", lookup))
        self.assertEqual((stats["failed"], stats["successful"]), (1, 1))
        self.assertEqual((items[2].status, items[1].status), ("failed", "success"))
        self.assertNotIn("private data", items[2].message)
        self.assertEqual((await self.session.get(ScrapeJob, key)).processed_games, 2)

    async def test_timeout_and_authorization_are_not_no_match_or_raw_errors(self):
        self.game()
        for exc, expected in [
            (asyncio.TimeoutError(), "completed"),
            (OAuthTokenError("private data"), "failed"),
        ]:
            lookup = source("nextmoe", None)
            lookup.search_best.side_effect = exc
            _, stats, rows = await self.batch(lookup)
            self.assertEqual(stats["status"], expected)
            self.assertEqual(rows[1].status, "source_error")
            self.assertNotIn("private data", rows[1].message)

    async def test_real_decoder_rejects_html_and_chooses_actual_dimensions_and_language(self):
        self.game(cover_path="missing.jpg")
        result = ScraperResult(
            title="Game",
            source_name="steam",
            source_id="7",
            cover_url="bad",
            hero_url="bad-bg",
            background_media=[("artwork", "bad-bg")],
        )
        with patch("services.agent.images.remote_image_bytes", AsyncMock(return_value=b"<html>ok</html>")):
            _, stats, items = await self.batch(source("steam", result), mode="images")
        self.assertEqual((stats["successful"], items[1].status), (0, "image_failed"))
        self.assertEqual((await self.session.get(Game, 1)).cover_path, "missing.jpg")
        result.cover_urls = ["shot", "other", "cn-wide", "ja", "cn", "grid"]
        result.screenshot_urls = ["shot"]
        result.cover_metadata = {
            "cn-wide": {"language": "zh"},
            "ja": {"language": "ja"},
            "cn": {"language": "zh-Hans", "width": 300, "height": 100},
            "other": {"work_id": 8},
            "grid": {"kind": "collage"},
        }
        payloads = {"shot": png(190, 90), "cn-wide": png(200, 120), "ja": png(), "cn": png(130, 190)}

        async def fetch(client, url):
            self.assertNotIn(url, ["grid", "other"])
            return payloads.get(url, b"<html>")

        with patch("services.agent.images.remote_image_bytes", fetch):
            chosen = await choose_images([result], None, True, True, Outcome())
        self.assertEqual(chosen, {"cover_path": payloads["cn"], "bg_path": payloads["shot"]})

    async def test_image_replacement_keeps_shared_files_and_skips_identical_content(self):
        shared = self.cfg.covers_path / 'shared.png'
        shared.write_bytes(png())
        self.game(1, cover_path=str(shared))
        self.game(2, cover_path=str(shared))
        lookup = source('steam', ScraperResult(title='Game', source_id='1'))
        images = {'cover_path': png(124, 190)}
        with patch.object(regular, 'choose_images', AsyncMock(return_value=images)):
            await self.batch(lookup, ids=[1], mode='images')
            first = Path((await self.session.get(Game, 1)).cover_path)
            self.assertEqual(first.read_bytes(), images['cover_path'])
            self.assertTrue(shared.is_file())
            _, _, rows = await self.batch(lookup, ids=[1], mode='images')
            self.assertEqual(rows[1].status, 'unchanged')
            images['cover_path'] = png(133, 199)
            await self.batch(lookup, ids=[1], mode='images')
        self.assertFalse(first.exists())
        self.assertTrue(shared.is_file())

    async def test_edition_evidence_blocks_an_inconsistent_binding(self):
        self.game(steam_id='7')
        lookup = source('steam', ScraperResult(title='Game 2', source_id='7', description='Wrong'))
        _, _, rows = await self.batch(lookup)
        self.assertEqual(rows[1].status, 'review')
        self.session.add(GameVersion(game_id=1, platform='PC', filename='Game FD.zip', file_path='/Game FD.zip'))
        lookup = source('steam', ScraperResult(title='Game', source_id='7', description='Wrong'))
        _, _, rows = await self.batch(lookup)
        self.assertEqual(rows[1].status, 'review')
        lookup.search_best.assert_not_called()
        self.assertIsNone((await self.session.get(Game, 1)).description)

    async def test_permissions_safe_summary_invalid_scope_and_retry(self):
        self.game(1, "Sensitive title")
        self.game(2, metadata_locked=True)
        key, _, _ = await self.batch(source("steam", None))
        path = f"/api/scrape/jobs/{key}"
        with patch.object(scraper, "launch_scrape") as launch:
            for body in (
                {"game_ids": []},
                {"game_ids": None},
                {"mode": "oops"},
                {"sources": []},
                {"sources": ["nextmoe"]},
                {"sources": ["steam", "bangumi"]},
            ):
                resp = await self.client.post("/api/scrape/batch", json=body)
                self.assertIn(resp.status_code, (400, 422), resp.text)
            self.user.role = "user"
            for method, endpoint in [("GET", "/items"), ("GET", ""), ("POST", "/retry")]:
                self.assertEqual((await self.client.request(method, path + endpoint)).status_code, 403)
            summary = await self.client.get("/api/scrape/jobs")
            self.assertEqual(summary.status_code, 200)
            self.assertNotIn("Sensitive", summary.text)
            self.assertNotIn("request", summary.text)
            self.user.role = "admin"
            page = (await self.client.get(path + "/items?limit=1")).json()
            self.assertTrue(page["has_more"])
            self.assertEqual(page["retryable"], 1)
            launch.assert_not_called()
            response = await self.client.post(path + "/retry")
            self.assertEqual(response.status_code, 200, response.text)
            request = launch.call_args.args[0].request
            self.assertEqual(
                (request["game_ids"], request["sources"], request["mode"]), ([1], ["steam"], "metadata")
            )
            self.app.dependency_overrides.clear()
            for method, endpoint in [
                ("GET", "/api/scrape/jobs"),
                ("GET", path + "/items"),
                ("POST", path + "/retry"),
            ]:
                self.assertIn((await self.client.request(method, endpoint)).status_code, (401, 403))

    async def test_http_worker_persists_details_and_retries_only_failed_rows(self):
        self.game(1, 'Saved')
        self.game(2, 'Retry')
        await self.session.commit()
        loop = asyncio.get_running_loop()
        done = asyncio.Event()
        calls = []

        async def search(query, *args, **kwargs):
            calls.append(query)
            if query == 'Retry' and calls.count(query) == 1:
                return None
            return ScraperResult(title=query, source_id='1' if query == 'Saved' else '2', description='Imported')

        async def worker(*args, **kwargs):
            try:
                await regular.run_batch_scrape(*args, **kwargs)
            finally:
                loop.call_soon_threadsafe(done.set)

        with patch.object(scraper, 'run_batch_scrape', worker), patch.object(SteamScraper, 'search_best', side_effect=search):
            resp = await self.client.post('/api/scrape/batch', json={'game_ids': [1, 2], 'mode': 'metadata'})
            self.assertEqual(resp.status_code, 200, resp.text)
            await asyncio.wait_for(done.wait(), 5)
            done.clear()
            path = f"/api/scrape/jobs/{resp.json()['job_id']}"
            items = (await self.client.get(path + '/items')).json()
            self.assertEqual(items['counts'], {'success': 1, 'unmatched': 1})
            resp = await self.client.post(path + '/retry')
            self.assertEqual(resp.status_code, 200, resp.text)
            await asyncio.wait_for(done.wait(), 5)
            self.assertCountEqual(calls, ['Saved', 'Retry', 'Retry'])
            detail = (await self.client.get(f"/api/scrape/jobs/{resp.json()['job_id']}" )).json()
            self.assertEqual((detail['total_games'], detail['successful_games']), (1, 1))
            self.assertEqual((await self.session.get(Game, 2, populate_existing=True)).description, 'Imported')

    async def test_manual_search_and_apply_guard(self):
        self.game(steam_id='77')
        await self.session.commit()
        query = '/api/scrape/search?q=Game&source='
        self.assertEqual((await self.client.get(query + 'bangumi')).status_code, 400)
        row = ScraperResult(title='Game', source_id='77', aliases=['Another'], description='Match')
        with patch.object(SteamScraper, 'search', return_value=[row]):
            resp = await self.client.get(query + 'steam')
            self.assertEqual(resp.json()['results'][0]['alias'], 'Another')
            resp = await self.client.post('/api/games/1/scrape')
            self.assertEqual(resp.status_code, 200, resp.text)
            self.assertEqual(resp.json()['outcome'], 'partial')
        resp = await self.client.post('/api/games/1/scrape-apply?source=steam&source_id=88&description=Bad')
        self.assertEqual(resp.status_code, 409)
        self.assertEqual((await self.session.get(Game, 1, populate_existing=True)).description, 'Match')

    async def test_server_continues_only_complete_scans(self):
        for status, count in [("cancelled", 0), ("failed", 1), ("completed", 2), ("completed", 3)]:

            async def scan(*args, **kwargs):
                scan_state.update(status=status)
                return {"status": status, "roots_scanned": count}

            with (
                patch.dict(scan_state, status="idle"),
                patch.object(roots, "run_scan", scan),
                patch.object(scraper, "launch_scrape") as launch,
            ):
                response = await self.client.post("/api/roots/refresh-all?scrape=true")
                self.assertEqual(response.status_code, 200, response.text)
                await asyncio.gather(*roots._background_tasks)
                key = response.json()["scrape_job_id"]
                job = await self.session.get(ScrapeJob, key)
                if count == 3:
                    launch.assert_called_once()
                    self.assertEqual(job.request["scan_id"], response.json()["run_id"])
                    self.assertEqual(job.request["root_ids"], [1, 2, 3])
                else:
                    launch.assert_not_called()
                    self.assertEqual(
                        job.status, JobStatus.CANCELLED if status == "cancelled" else JobStatus.FAILED
                    )

    async def test_old_database_upgrades_and_retains_job_totals(self):
        self.session.add(
            ScrapeJob(status=JobStatus.COMPLETED, total_games=3, completed_games=3, failed_games=1)
        )
        await self.session.commit()
        async with self.engine.begin() as db:
            await db.exec_driver_sql("DROP TABLE scrape_items")
            for field in ("partial_games", "skipped_games", "request", "processed_games"):
                await db.exec_driver_sql(f"ALTER TABLE scrape_jobs DROP COLUMN {field}")
        await database.create_tables()
        await database.create_tables()
        result = await self.session.execute(
            text("SELECT partial_games, skipped_games, request, processed_games FROM scrape_jobs")
        )
        self.assertEqual(result.one(), (0, 0, None, 3))
        self.assertEqual(list(await self.session.scalars(select(ScrapeItem))), [])

    async def test_config_and_matching_consistency(self):
        self.cfg.scrapers.enabled_scrapers = ["steam", "nextmoe"]
        self.assertEqual([s.source_name for s in regular._build_scrapers(self.cfg)], ["nextmoe"])
        with self.assertRaises(OAuthTokenError):
            await NextMoeScraper().search_best("Game")
        self.assertEqual(_external_ids({"refs": ["vndb:r2", "steam:1", "steam:2"]}), {})
        self.assertIsNone(SteamScraper._pick_best([{"id": i, "name": "Game"} for i in (1, 2)], "Game"))
        rows = [
            ScraperResult(title="Game", developer=dev, source_id=str(i))
            for i, dev in enumerate(["A", "B"], 1)
        ]
        self.assertIsNone(pick_best_scraper_result("Game", rows))
        self.assertEqual(pick_best_scraper_result("Game", rows, company_hint="B"), rows[1])
        for suffix in ["2", " II", " 完全版", "合集", " FD", "+", " Remake", " 体験版"]:
            self.assertIsNone(
                pick_best_scraper_result("Game", [ScraperResult(title="Game" + suffix, aliases=["Game"])])
            )

    async def test_provider_tokens_stay_on_their_own_origin(self):
        bgm = BangumiScraper(token="fixture")
        bgm._request_with_retry = AsyncMock(return_value=httpx.Response(200, json={"id": 3, "list": []}))
        for host in [BGM_MAIN, BGM_MIRROR]:
            await bgm._do_search(host, "Game", 1)
            await bgm._get_subject(host, "3", 1)
        self.assertEqual(
            [call.kwargs["headers"].get("Authorization") for call in bgm._request_with_retry.await_args_list],
            ["Bearer fixture", "Bearer fixture", None, None],
        )
        vndb = VndbKanaScraper(token="fixture")
        vndb._request_with_retry = AsyncMock(return_value=httpx.Response(200, json={"results": []}))
        await vndb.search("v17")
        self.assertEqual(
            vndb._request_with_retry.await_args.kwargs["headers"]["Authorization"], "Token fixture"
        )
        await vndb.close()
        for binding, expected in [(None, "app"), ("bound", "bound")]:
            nm = NextMoeScraper(api_key="app", token_provider=AsyncMock(return_value=binding))
            nm._request_with_retry = AsyncMock(
                return_value=httpx.Response(200, json={"id": 3, "display_name": "Game"})
            )
            await nm.search_best("3")
            self.assertEqual(
                nm._request_with_retry.await_args.kwargs["headers"]["Authorization"], "Bearer " + expected
            )
