"""NextMoe scraper — six-source aggregated catalog via the open API v2."""

from __future__ import annotations

import logging
import re

import httpx
from services.oauth_tokens import OAuthReauthRequired, OAuthTokenError, TokenProvider

from .base import (
    MAX_SCRAPED_TAGS,
    BaseScraper,
    ScrapedTag,
    ScraperResult,
    clean_title,
    cover_candidates,
    normalize_alias_key,
)

logger = logging.getLogger(__name__)

NEXTMOE_API_BASE = "https://api.nextmoe.dev/v2"
NEXTMOE_USER_AGENT = "SenaRepo/0.1 (https://github.com/404-GCross/Sena-Repo)"

_LIST_INCLUDE = "titles,refs,companies,intros,covers,tags"
_DETAIL_INCLUDE = "screenshots,playtimes"
_SEARCH_LIMIT = 5
_EXTERNAL_ID_SOURCES = {"vndb", "bangumi", "steam"}
_CHINESE_LANGS = ("zh-hans", "zh-cn", "zh-sg", "zh")
# Maker roles share the top rank so circle/brand credits beat a publisher.
_COMPANY_ROLE_RANK = {
    "developer": 0,
    "brand": 0,
    "circle": 0,
    "publisher": 1,
}


def _log_request_id(path: str, resp: httpx.Response) -> None:
    """Keep NextMoe's X-Request-ID in the logs so failures can be reported."""
    request_id = resp.headers.get("X-Request-ID", "")
    if request_id:
        logger.warning(
            "NextMoe %s failed with %s (X-Request-ID: %s)",
            path,
            resp.status_code,
            request_id,
        )
    else:
        logger.warning("NextMoe %s failed with %s", path, resp.status_code)


class NextMoeScraper(BaseScraper):
    """Scrape NextMoe's aggregated VNDB/Bangumi/DLsite catalog."""

    source_name = "nextmoe"
    max_retries = 2
    retry_delay = 1.5
    # Free tier allows 60 requests/minute.
    throttle_interval = 1.1

    def __init__(
        self,
        proxy: str = "",
        client: httpx.AsyncClient | None = None,
        api_key: str = "",
        token_provider: TokenProvider | None = None,
    ):
        super().__init__(proxy=proxy, client=client)
        self._api_key = api_key
        self._token_provider = token_provider

    async def search(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> list[ScraperResult]:
        keyword = clean_title(name)
        if not keyword:
            return []
        client_kwargs = {"timeout": httpx.Timeout(20.0)}
        if self.proxy:
            client_kwargs["proxy"] = self.proxy
        async with httpx.AsyncClient(**client_kwargs) as client:
            try:
                if refs_hint:
                    refs_results = await self._search_by_refs(client, refs_hint)
                    if refs_results:
                        return refs_results

                work_id = _normalize_work_id(keyword)
                if work_id:
                    detail = await self._get_work(client, work_id)
                    return [detail] if detail else []

                candidates = [
                    parsed
                    for item in await self._search_items(client, keyword)
                    if (parsed := _parse_work(item))
                ]
                # Only the first candidate gets the detail blocks (covers,
                # screenshots); the collection lanes reject those includes.
                if candidates and candidates[0].source_id:
                    detail = await self._get_work(
                        client, candidates[0].source_id, candidates[0]
                    )
                    if detail:
                        candidates[0] = detail
                return candidates
            except OAuthTokenError:
                raise
            except Exception as e:
                self.last_issue = self.last_issue or 'NextMoe 响应异常'
                logger.warning('NextMoe search failed: %s', type(e).__name__)
                return []

    async def search_best(
        self,
        name: str,
        company_hint: str | None = None,
        refs_hint: str | None = None,
    ) -> ScraperResult | None:
        """Batch path: one list request per game, plus the winner's detail.

        The detail endpoint is the only source of playtimes, covers and
        screenshots, so the picked work is hydrated once.
        """
        keyword = clean_title(name)
        if not keyword:
            return None
        client_kwargs = {"timeout": httpx.Timeout(20.0)}
        if self.proxy:
            client_kwargs["proxy"] = self.proxy
        async with httpx.AsyncClient(**client_kwargs) as client:
            try:
                if refs_hint:
                    refs_candidates = await self._search_by_refs(client, refs_hint)
                    if len({r.source_id for r in refs_candidates}) > 1:
                        self.last_issue = '候选存在歧义，外部编号对应多个作品'
                        return None
                    best = refs_candidates[0] if refs_candidates else None
                    if best:
                        return await self._hydrate_work(client, best)

                work_id = _normalize_work_id(keyword)
                if work_id:
                    return await self._get_work(client, work_id)

                candidates = [
                    parsed
                    for item in await self._search_items(client, keyword)
                    if (parsed := _parse_work(item))
                ]
                best = self.pick(keyword, candidates, company_hint)
                return await self._hydrate_work(client, best) if best else None
            except OAuthTokenError:
                raise
            except Exception as e:
                self.last_issue = self.last_issue or 'NextMoe 响应异常'
                logger.warning('NextMoe search failed: %s', type(e).__name__)
                return None

    async def _hydrate_work(
        self,
        client: httpx.AsyncClient,
        result: ScraperResult,
    ) -> ScraperResult:
        if not result.source_id:
            return result
        try:
            detail = await self._get_work(client, result.source_id, result)
        except OAuthTokenError:
            raise
        except Exception as e:
            logger.warning(
                "NextMoe detail hydration failed for %s: %s",
                result.source_id,
                type(e).__name__,
            )
            return result
        return detail or result

    async def _api_get(
        self,
        client: httpx.AsyncClient,
        path: str,
        params: dict[str, str],
    ) -> dict:
        user_token = await self._token_provider(False) if self._token_provider else None
        token = user_token or self._api_key.strip()
        if not token:
            raise OAuthTokenError('NextMoe 未配置应用密钥，也没有可用的账号授权')
        for attempt in range(2):
            try:
                resp = await self._request_with_retry(
                    client, 'GET', f'{NEXTMOE_API_BASE}{path}', params=params,
                    headers={'Accept': 'application/json', 'Authorization': f'Bearer {token}',
                             'User-Agent': NEXTMOE_USER_AGENT},
                )
                payload = resp.json()
                if not isinstance(payload, dict):
                    raise ValueError('NextMoe 响应无效')
                return payload
            except httpx.HTTPStatusError as e:
                _log_request_id(path, e.response)
                if e.response.status_code not in (401, 403):
                    raise
                if user_token and not attempt and e.response.status_code == 401:
                    token = await self._token_provider(True)
                    if token:
                        continue
                raise OAuthReauthRequired('NextMoe 授权不足或已失效，请检查绑定或应用密钥') from None

    async def _search_by_refs(
        self,
        client: httpx.AsyncClient,
        refs: str,
    ) -> list[ScraperResult]:
        payload = await self._api_get(
            client,
            "/catalog/works",
            {"refs": refs, "nsfw": "true", "include": _LIST_INCLUDE},
        )
        items = payload.get("items")
        if not isinstance(items, list):
            raise ValueError('NextMoe 编号响应无效')
        return [
            parsed
            for item in items
            if isinstance(item, dict) and (parsed := _parse_work(item))
        ]

    async def _search_items(
        self,
        client: httpx.AsyncClient,
        keyword: str,
    ) -> list[dict]:
        payload = await self._api_get(
            client,
            "/catalog/works",
            {
                "q": keyword,
                "limit": str(_SEARCH_LIMIT),
                "nsfw": "true",
                "include": _LIST_INCLUDE,
            },
        )
        items = payload.get("items")
        if not isinstance(items, list):
            raise ValueError('NextMoe 搜索响应无效')
        return [item for item in items if isinstance(item, dict)]

    async def _get_work(
        self,
        client: httpx.AsyncClient,
        work_id: str,
        fallback: ScraperResult | None = None,
    ) -> ScraperResult | None:
        normalized_id = _normalize_work_id(work_id)
        if not normalized_id:
            return fallback
        params = {
            "nsfw": "true",
            "include": f"{_LIST_INCLUDE},{_DETAIL_INCLUDE}",
        }
        expected = normalized_id
        try:
            payload = await self._api_get(
                client, f"/catalog/works/{normalized_id}", params
            )
        except httpx.HTTPStatusError as e:
            merged_id = _merged_target(e)
            if not merged_id:
                if e.response.status_code == 404:
                    return fallback
                raise
            expected = merged_id
            payload = await self._api_get(client, f'/catalog/works/{merged_id}', params)
        if _normalize_work_id(payload.get('id')) != expected:
            self.last_issue = '候选详情与请求编号不符'
            return None
        return _parse_work(payload) or fallback


def _parse_work(item: dict) -> ScraperResult | None:
    if not isinstance(item, dict):
        return None
    work_id = str(item.get("id") or "").strip()
    title = _work_title(item)
    if not work_id and not title:
        return None
    primary_cover = _image_url(item.get("cover"))
    banner = _image_url(item.get("banner"))
    cover_urls = cover_candidates(
        _cover_rows(item.get("covers")),
        primary=primary_cover,
    )
    description = _work_description(item)
    if not description and item.get("intros"):
        _log_unparsed_intros(item)
    return ScraperResult(
        title=title,
        developer=_companies_label(item),
        description=description,
        release_date=_normalize_date(item.get("release_date")),
        cover_url=primary_cover or (cover_urls[0] if cover_urls else ""),
        cover_urls=cover_urls,
        cover_metadata={
            _cover_row_url(c): {
                "width": _cover_row_size(c)[0],
                "height": _cover_row_size(c)[1],
                "language": c.get("language") or c.get("lang") or "",
                'original_language': item.get('original_language') or '',
                'kind': c.get('kind') or c.get('type'),
                'layout': c.get('layout'),
                'release_title': c.get('release_title') if isinstance(c.get('release_title'), str) else '',
                'work_id': c.get('work_id'),
            }
            for c in [item.get('cover'), *(item.get('covers') or [])]
            if isinstance(c, dict) and _cover_row_url(c)
        },
        external_ids=_external_ids(item),
        hero_url=banner,
        background_media=[("artwork", banner)] if banner else [],
        screenshot_urls=_image_urls(item.get("screenshots")),
        length_minutes=_playtime_minutes(item),
        source_id=work_id,
        source_name=NextMoeScraper.source_name,
        is_nsfw=_content_rating_nsfw(item),
        tags=_work_tags(item),
        aliases=_title_aliases(item),
        cover_titles=_cover_titles(item),
    )


def _cover_titles(item):
    values = [item.get('display_name'), item.get('latin')]
    localized = item.get('localized')
    if isinstance(localized, dict):
        for entry in localized.values():
            value, machine = _localized_entry(entry)
            if not machine:
                values.append(value)
    for row in item.get('titles') or []:
        if isinstance(row, dict) and not row.get('is_machine') and row.get('title_kind') not in ('alias', 'abbreviation'):
            values.extend((row.get('title'), row.get('latin')))
    return list(dict.fromkeys(v.strip() for v in values if isinstance(v, str) and v.strip()))


def _work_title(item: dict) -> str:
    return (
        _localized_title(item)
        or str(item.get("display_name") or "").strip()
        or str(item.get("latin") or "").strip()
    )


def _localized_title(item: dict) -> str:
    localized = item.get("localized")
    if not isinstance(localized, dict):
        return ""
    machine = ""
    for lang, entry in localized.items():
        value, is_machine = _localized_entry(entry)
        if not value:
            continue
        key = str(lang or "").strip().lower()
        if key not in _CHINESE_LANGS:
            continue
        if is_machine:
            machine = machine or value
        else:
            return value
    return machine


def _localized_entry(entry) -> tuple[str, bool]:
    if isinstance(entry, str):
        return entry.strip(), False
    if isinstance(entry, dict):
        value = str(entry.get("value") or entry.get("text") or "").strip()
        return value, bool(entry.get("is_machine"))
    return "", False


def _title_aliases(item: dict) -> list[str]:
    """Collect alias-kind titles, machine translations last.

    The titles block also carries official rows (already used as the display
    title) and abbreviations, which are not aliases.
    """
    titles = item.get("titles")
    if not isinstance(titles, list):
        return []
    authored: list[str] = []
    machine: list[str] = []
    for entry in titles:
        if not isinstance(entry, dict):
            continue
        if str(entry.get("title_kind") or "").strip().lower() != "alias":
            continue
        target = machine if entry.get("is_machine") else authored
        title_text = str(entry.get("title") or "").strip()
        latin_text = str(entry.get("latin") or "").strip()
        if title_text:
            target.append(title_text)
        if latin_text and normalize_alias_key(latin_text) != normalize_alias_key(title_text):
            target.append(latin_text)
    return authored + machine


def _companies_label(item: dict) -> str:
    companies = item.get("companies")
    if not isinstance(companies, list):
        return ""
    ranked: list[tuple[int, str]] = []
    for index, entry in enumerate(companies):
        if isinstance(entry, str):
            name, role = entry.strip(), ""
        elif isinstance(entry, dict):
            name = str(
                entry.get("display_name") or entry.get("name") or ""
            ).strip()
            role = str(entry.get("attribution_role") or "").strip().lower()
        else:
            continue
        if not name:
            continue
        ranked.append((_COMPANY_ROLE_RANK.get(role, 2), name))
    ranked.sort(key=lambda pair: pair[0])
    names: list[str] = []
    for _, name in ranked:
        if name not in names:
            names.append(name)
    return ", ".join(names[:3])


_INTRO_TEXT_KEYS = ("intro", "text", "value", "description", "body", "content")
_INTRO_LANG_KEYS = ("lang", "intro_lang", "language", "locale")


def _work_description(item: dict) -> str:
    """Pick the best intro row.

    The API serves one row per language, machine translations are flagged
    rather than hidden, so authored rows win and Chinese comes first.
    """
    authored_zh = ""
    machine_zh = ""
    authored = ""
    machine = ""
    for lang, text, is_machine in _intro_rows(item.get("intros")):
        if not text:
            continue
        if lang.startswith("zh"):
            if is_machine:
                machine_zh = machine_zh or text
            else:
                authored_zh = authored_zh or text
        elif is_machine:
            machine = machine or text
        else:
            authored = authored or text
    best = authored_zh or machine_zh or authored or machine
    return best[:2000]


def _intro_rows(value) -> list[tuple[str, str, bool]]:
    """Normalise the intro block, which arrives either as rows or as a map."""
    if isinstance(value, dict):
        rows: list[tuple[str, str, bool]] = []
        for lang, entry in value.items():
            if isinstance(entry, dict):
                rows.append(
                    (
                        _intro_lang(entry) or str(lang or "").strip().lower(),
                        _intro_text(entry),
                        bool(entry.get("is_machine")),
                    )
                )
            else:
                rows.append(
                    (str(lang or "").strip().lower(), str(entry or "").strip(), False)
                )
        return rows
    if not isinstance(value, list):
        return []
    rows = []
    for entry in value:
        if isinstance(entry, str):
            rows.append(("", entry.strip(), False))
        elif isinstance(entry, dict):
            rows.append(
                (
                    _intro_lang(entry),
                    _intro_text(entry),
                    bool(entry.get("is_machine")),
                )
            )
    return rows


def _intro_text(entry: dict) -> str:
    for key in _INTRO_TEXT_KEYS:
        text = str(entry.get(key) or "").strip()
        if text:
            return text
    return ""


def _intro_lang(entry: dict) -> str:
    for key in _INTRO_LANG_KEYS:
        lang = str(entry.get(key) or "").strip().lower()
        if lang:
            return lang
    return ""


def _external_ids(item: dict) -> dict[str, str]:
    """Map the work's identity anchors to the id columns we store.

    Works carry both work-level anchors (VNDB `v####`) and their release
    refs (`r####`); the API sorts refs by id, so a plain first-wins pick
    would store a release id where a VN id belongs.
    """
    ids: dict[str, set[str]] = {}
    for source, external_id in _ref_rows(item.get("refs")):
        key = source.strip().lower()
        if key not in _EXTERNAL_ID_SOURCES or not external_id:
            continue
        if _external_id_rank(key, external_id) == 0:
            ids.setdefault(key, set()).add(external_id.lower())
    return {key: next(iter(values)) for key, values in ids.items() if len(values) == 1}


def _external_id_rank(source: str, external_id: str) -> int:
    """0 = work-level anchor, 1 = release-level fallback."""
    if source == "vndb":
        return 0 if re.fullmatch(r"v\d+", external_id, re.IGNORECASE) else 1
    if source in {"bangumi", "steam"}:
        return 0 if external_id.isdigit() else 1
    return 1


def _ref_rows(value) -> list[tuple[str, str]]:
    """Anchors arrive as `source:external_id` strings or as rows."""
    rows: list[tuple[str, str]] = []
    if isinstance(value, dict):
        for source, entry in value.items():
            rows.append((str(source or ""), _ref_id(entry)))
        return rows
    if not isinstance(value, list):
        return []
    for entry in value:
        if isinstance(entry, str):
            source, _, external_id = entry.partition(":")
            rows.append((source, external_id.strip()))
        elif isinstance(entry, dict):
            rows.append(
                (
                    _first_text(entry, ("source", "kind", "type", "provider")),
                    _ref_id(entry),
                )
            )
    return rows


def _ref_id(value) -> str:
    if isinstance(value, dict):
        return _first_text(value, ("external_id", "id", "value", "slug"))
    return str(value or "").strip()


def _first_text(entry: dict, keys: tuple[str, ...]) -> str:
    for key in keys:
        text = str(entry.get(key) or "").strip()
        if text:
            return text
    return ""


def _playtime_minutes(item: dict) -> int:
    """Collapse the multi-source playtimes block into a single average.

    NextMoe keeps upstream values side by side instead of normalising them,
    so prefer its own aggregate row and fall back to the most voted row.
    """
    rows = _playtime_rows(item.get("playtimes"))
    for source, minutes, _ in rows:
        if source == "nextmoe" and minutes > 0:
            return minutes
    best_minutes = 0
    best_votes = -1
    for _, minutes, votes in rows:
        if minutes > 0 and votes > best_votes:
            best_votes = votes
            best_minutes = minutes
    return best_minutes


def _playtime_rows(value) -> list[tuple[str, int, int]]:
    if isinstance(value, dict):
        value = [value]
    if not isinstance(value, list):
        return []
    rows: list[tuple[str, int, int]] = []
    for entry in value:
        if not isinstance(entry, dict):
            continue
        rows.append(
            (
                str(entry.get("source") or "").strip().lower(),
                _playtime_int(entry.get("minutes")),
                _playtime_int(entry.get("vote_count")),
            )
        )
    return rows


def _playtime_int(value) -> int:
    try:
        return int(value)
    except (TypeError, ValueError):
        return 0


def _log_unparsed_intros(item: dict) -> None:
    intros = item.get("intros")
    first = intros[0] if isinstance(intros, list) and intros else intros
    keys = sorted(first.keys()) if isinstance(first, dict) else None
    logger.warning(
        "NextMoe intro block unparsed: type=%s entry_type=%s entry_keys=%s",
        type(intros).__name__,
        type(first).__name__,
        keys,
    )


def _image_url(value) -> str:
    if isinstance(value, str):
        url = value.strip()
        return url if url.startswith(("http://", "https://")) else ""
    if isinstance(value, dict):
        for key in ("url", "image_url", "src"):
            url = _image_url(value.get(key))
            if url:
                return url
    return ""


def _image_urls(value) -> list[str]:
    if not isinstance(value, list):
        return []
    urls: list[str] = []
    for entry in value:
        url = _image_url(entry)
        if url and url not in urls:
            urls.append(url)
    return urls


def _cover_rows(value) -> list[tuple[str, int, int, int]]:
    if not isinstance(value, list):
        return []
    rows: list[tuple[str, int, int, int]] = []
    for entry in value:
        url = _cover_row_url(entry)
        if not url:
            continue
        width, height = _cover_row_size(entry)
        rows.append((url, width, height, _cover_row_votes(entry)))
    return rows


def _cover_row_url(value) -> str:
    url = _image_url(value)
    if url:
        return url
    if isinstance(value, dict):
        return _image_url(value.get("image")) or _image_url(value.get("media"))
    return ""


def _cover_row_size(value) -> tuple[int, int]:
    if not isinstance(value, dict):
        return (0, 0)
    for candidate in (value, value.get("image"), value.get("media")):
        if not isinstance(candidate, dict):
            continue
        try:
            width = int(candidate.get("width") or 0)
            height = int(candidate.get("height") or 0)
        except (TypeError, ValueError):
            continue
        if width > 0 and height > 0:
            return (width, height)
    return (0, 0)


def _cover_row_votes(value) -> int:
    if not isinstance(value, dict):
        return 0
    try:
        return int(value.get("votes") or 0)
    except (TypeError, ValueError):
        return 0


def _content_rating_nsfw(item: dict) -> bool | None:
    rating = str(item.get("content_rating") or "").strip().lower()
    if rating == "r18":
        return True
    if rating in {"all_ages", "sensitive"}:
        return False
    return None


def _work_tags(item: dict) -> list[ScrapedTag]:
    tags = item.get("tags")
    if not isinstance(tags, list):
        return []
    result: list[ScrapedTag] = []
    seen: set[str] = set()
    for entry in tags:
        name, rating, spoiler = _parse_tag(entry)
        key = name.casefold()
        if not name or key in seen:
            continue
        seen.add(key)
        result.append(ScrapedTag(name=name, rating=rating, is_spoiler=spoiler))
    result.sort(key=lambda tag: tag.rating, reverse=True)
    return result[:MAX_SCRAPED_TAGS]


def _parse_tag(entry) -> tuple[str, float, bool]:
    if isinstance(entry, str):
        return entry.strip(), 0.0, False
    if isinstance(entry, dict):
        return (
            _tag_name(entry),
            _tag_rating(entry),
            _tag_spoiler(entry),
        )
    return "", 0.0, False


def _tag_name(entry: dict) -> str:
    name = entry.get("name")
    if isinstance(name, str) and name.strip():
        return name.strip()
    if isinstance(name, dict):
        for key in ("zh-cn", "zh-Hans", "zh-hans", "zh", "en", "ja"):
            value = name.get(key)
            if isinstance(value, str) and value.strip():
                return value.strip()
        for value in name.values():
            if isinstance(value, str) and value.strip():
                return value.strip()
    display = entry.get("display_name")
    if isinstance(display, str) and display.strip():
        return display.strip()
    return str(entry.get("slug") or "").strip()


def _tag_rating(entry: dict) -> float:
    for key in ("rating", "score", "votes", "count"):
        try:
            value = float(entry.get(key))
        except (TypeError, ValueError):
            continue
        if value:
            return value
    return 0.0


def _tag_spoiler(entry: dict) -> bool:
    value = entry.get("spoiler")
    if isinstance(value, bool):
        return value
    if isinstance(value, str):
        return value.strip().lower() not in {"", "none", "false", "0"}
    if isinstance(value, (int, float)):
        return value > 0
    return False


def _normalize_work_id(value: object) -> str:
    text = str(value or "").strip()
    if not text.isdigit():
        return ""
    return text if int(text) > 0 else ""


def _normalize_date(value: object) -> str:
    text = str(value or "").strip()
    if not text:
        return ""
    return text.split("T", 1)[0]


def _merged_target(exc: httpx.HTTPStatusError) -> str:
    if exc.response.status_code != 404:
        return ""
    try:
        body = exc.response.json()
    except Exception:
        return ""
    if not isinstance(body, dict) or body.get("code") != "ENTITY_MERGED":
        return ""
    return str(body.get("current_id") or "").strip()
