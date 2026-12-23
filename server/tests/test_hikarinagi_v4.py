from __future__ import annotations

import unittest
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch
from urllib.parse import parse_qs

import httpx

from api import settings
from config import Config
from services.oauth_tokens import OAuthTokenError
from services.scraper.hikarinagi import HikarinagiScraper


def success(data):
    return httpx.Response(200, json={"success": True, "data": data})


def game(ident, **fields):
    return {"type": "GALGAME", "id": ident, "title": {"original": "Summer"}, **fields}


def merged(target):
    return httpx.Response(404, json={
        "success": False,
        "error": {"code": "WIKI_RESOURCE_MERGED", "details": {"merged_into": target}},
    })


class HikarinagiV4Tests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        throttle = patch.object(HikarinagiScraper, "_throttle", new_callable=AsyncMock)
        throttle.start()
        self.addCleanup(throttle.stop)

    def scraper(self, handler, **kwargs):
        client = httpx.AsyncClient(transport=httpx.MockTransport(handler))
        self.addAsyncCleanup(client.aclose)
        return HikarinagiScraper(client=client, **(kwargs or {"access_token": "fixture"}))

    async def test_original_title_matches_and_detail_preserves_precision_and_artwork(self):
        def upstream(request):
            self.assertEqual(request.url.host, "api.hikarinagi.org")
            self.assertEqual(request.headers["Authorization"], "Bearer fixture")
            if request.url.path == "/v4/search":
                self.assertEqual(dict(request.url.params), {
                    "q": "Summer", "types": "GALGAME", "page": "1", "page_size": "5",
                })
                return success({"items": [
                    {"type": "MANGA", "id": 1, "title": {"original": "Summer"}},
                    game(2, title={"original": "Summer 2"}),
                    game(3, title={"original": "Summer", "chinese": "夏日"}),
                ]})
            self.assertEqual(request.url.path, "/v4/galgames/3")
            return success(game(
                3, title={"original": "Summer", "chinese": "夏日", "english": None},
                aliases=["夏", "夏", None], nsfw=False, original_language="ja",
                intro={"chinese": "夏日故事", "chinese_machine_translated": True},
                release={"date": "2016-07", "precision": "MONTH"},
                developers=[{"name": "Studio", "producer_id": None}, {"name": "Studio"}],
                tags=[{"name": "校园", "likes": 5}, {"name": "夏天", "likes": 10}],
                covers=[
                    {"url": "https://img/a", "kind": "DIG", "width": 80, "height": 40, "language": "ja", "votes": 80},
                    {"url": "https://img/b", "kind": "DIG", "width": 80, "height": 40, "language": "zh", "votes": 70},
                    {"url": "https://img/c", "kind": "PKGFRONT", "width": 40, "height": 80, "language": "ja", "votes": 60},
                    {"url": "https://img/d", "kind": "DIG", "width": 40, "height": 80, "language": "zh-Hans", "votes": 2},
                ],
                screenshots=[{"url": "https://img/scene"}],
                external_ids=[{"site": "VNDB", "value": "r88"}, {"site": "VNDB", "value": "v17"},
                              {"site": "BANGUMI", "value": "23"}, {"site": "UNKNOWN", "value": "1"}],
            ))

        result = await self.scraper(upstream).search_best("Summer")
        self.assertEqual((result.title, result.source_id, result.developer), ("夏日", "3", "Studio"))
        self.assertEqual((result.description, result.release_date), ("夏日故事", "2016-07"))
        self.assertIs(result.is_nsfw, False)
        self.assertEqual(result.aliases, ["夏"])
        self.assertEqual([t.name for t in result.tags], ["夏天", "校园"])
        self.assertEqual(result.external_ids, {"vndb": "v17", "bangumi": "23"})
        self.assertEqual(result.cover_urls, [f"https://img/{key}" for key in "dcba"])
        self.assertEqual(result.cover_metadata[result.cover_url]["language"], "zh-Hans")
        self.assertEqual(result.screenshot_urls, ["https://img/scene"])

    async def test_hidden_work_is_not_restored_from_search_and_merges_are_deduplicated(self):
        def upstream(request):
            if request.url.path == "/v4/search":
                return success({"items": [game(1), game(2), game(3)]})
            if request.url.path == "/v4/galgames/1":
                return httpx.Response(404, json={"error": {"code": "GALGAME_NOT_FOUND"}})
            if request.url.path == "/v4/galgames/2":
                return merged(3)
            self.assertEqual(request.url.path, "/v4/galgames/3")
            return success(game(3, release={"date": "2016"}, intro=None, covers=None,
                                screenshots=[{"url": "https://img/scene"}], developers=[],
                                external_ids=[{"site": "VNDB", "value": "v1"}, {"site": "VNDB", "value": "v2"}]))

        scraper = self.scraper(upstream)
        for results in (await scraper.search("Summer"), await scraper.search("2")):
            self.assertEqual([r.source_id for r in results], ["3"])
            row = results[0]
            self.assertEqual((row.release_date, row.description, row.cover_url), ("2016", "", ""))
            self.assertIsNone(row.is_nsfw)
            self.assertEqual(row.external_ids, {})

    async def test_search_summary_survives_temporary_outage_but_is_not_auto_applied(self):
        def upstream(request):
            if request.url.path == "/v4/search":
                return success({"items": [game(
                    7, date={"date": "2022", "precision": "YEAR"},
                    makers=[{"name": "Studio", "producer_id": None}],
                    cover={"url": "https://img/cover"}, nsfw=True,
                )]})
            self.assertEqual(request.url.path, "/v4/galgames/7")
            return httpx.Response(503)

        scraper = self.scraper(upstream)
        scraper.max_retries = 0
        row, = await scraper.search("Summer")
        self.assertEqual((row.developer, row.release_date, row.cover_url), ("Studio", "2022", "https://img/cover"))
        self.assertIs(row.is_nsfw, True)
        self.assertIsNone(await scraper.search_best("Summer"))

    async def test_merge_loop_invalid_target_and_wrong_identity_fail_closed(self):
        for reply in (merged(7), merged("../me"), success(game(8)), success(game(7, type="MANGA"))):
            calls = []

            def upstream(request):
                calls.append(request.url.path)
                return reply

            with self.subTest(reply=reply.status_code):
                self.assertIsNone(await self.scraper(upstream).search_best("7"))
            self.assertEqual(calls, ["/v4/galgames/7"])

    async def test_lookup_disambiguates_works_and_steam_release_parents(self):
        def upstream(request):
            if request.url.path == "/v4/lookup":
                params = dict(request.url.params)
                if params["site"] == "STEAM":
                    self.assertEqual(params, {"type": "RELEASE", "site": "STEAM", "values": "42"})
                    return success({"items": [{"value": "42", "matches": [
                        {"type": "RELEASE", "id": 80, "parents": [{"type": "GALGAME", "id": 11}]},
                    ]}]})
                self.assertEqual(params, {"type": "GALGAME", "site": "VNDB", "values": "v17"})
                return success({"items": [{"value": "v17", "matches": [game(11), game(12)]}]})
            self.assertIn(request.url.path, ["/v4/galgames/11", "/v4/galgames/12"])
            return success(game(int(request.url.path.rsplit('/', 1)[1])))

        scraper = self.scraper(upstream)
        self.assertEqual((await scraper.search_best("steam42")).source_id, "11")
        with self.assertLogs('services.scraper.hikarinagi', level='INFO') as logs:
            self.assertIsNone(await scraper.search_best("v17"))
        self.assertIn('ambiguous', logs.output[0])
        self.assertEqual([r.source_id for r in await scraper.search("v17")], ["11", "12"])

    async def test_401_renews_user_token_once_but_403_never_uses_app_token(self):
        responses = [401, 403]
        calls = []

        def upstream(request):
            self.assertEqual(request.url.path, "/v4/search")
            calls.append(request.headers["Authorization"])
            return httpx.Response(responses.pop(0))

        provider = AsyncMock(side_effect=["old", "fresh"])
        scraper = self.scraper(upstream, token_provider=provider, client_id="app", client_secret="test")
        with self.assertRaises(OAuthTokenError):
            await scraper.search("Summer")
        self.assertEqual(calls, ["Bearer old", "Bearer fresh"])
        self.assertEqual([call.args for call in provider.await_args_list], [(False,), (True,)])

    async def test_forbidden_does_not_refresh_and_rate_limit_honors_retry_after(self):
        provider = AsyncMock(return_value="user-token")
        scraper = self.scraper(lambda _: httpx.Response(403), token_provider=provider)
        with self.assertRaises(OAuthTokenError):
            await scraper.search("Summer")
        provider.assert_awaited_once_with(False)

        replies = [httpx.Response(429, headers={"Retry-After": "50"}), success(game(3))]
        scraper = self.scraper(lambda _: replies.pop(0))
        with patch('services.scraper.base.asyncio.sleep', new_callable=AsyncMock) as sleep:
            self.assertEqual((await scraper.search_best("3")).source_id, "3")
        sleep.assert_awaited_once_with(50.0)

    async def test_settings_probes_real_v4_catalog_shape_after_client_credentials(self):
        def upstream(request):
            if request.url.path == "/oidc/token":
                self.assertEqual(request.url.host, "id.hikarinagi.org")
                self.assertEqual(parse_qs(request.content.decode()), {
                    "grant_type": ["client_credentials"], "scope": ["catalog:read"],
                })
                return httpx.Response(200, json={"access_token": "app-fixture"})
            self.assertEqual(request.url.path, "/v4/search")
            self.assertEqual(request.url.params["types"], "GALGAME")
            self.assertEqual(request.headers["Authorization"], "Bearer app-fixture")
            return success(body)

        request = settings.HikarinagiTestRequest(client_id="app", client_secret="test", scope="catalog:read")
        for body, expected in (({"items": []}, True), ({"items": None}, False)):
            client = httpx.AsyncClient(transport=httpx.MockTransport(upstream))
            with patch.object(settings, "load_config", return_value=Config()), patch.object(httpx, "AsyncClient", return_value=client):
                result = await settings.test_hikarinagi(request, SimpleNamespace(id=1))
            self.assertEqual(result["ok"], expected)
