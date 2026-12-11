from __future__ import annotations

import asyncio
import dataclasses
import re

import httpx
from pydantic import BaseModel, Field, ValidationError

from services.agent.covers import CoverChecker, CoverDecision, _edition_markers, _title_keys, cover_title_index
from services.agent.cover_history import CoverHistory
from services.agent.providers import tool_spec
from services.agent.runtime import AgentBudget, object_schema
from services.scraper.base import ScraperResult
from services.scraper.orchestrator import _build_scrapers
from services.task_stop import stoppable_request


class Selection(BaseModel):
    candidate: int = Field(ge=0)
    cover: int | None = Field(default=None, ge=0)
    title: str = Field(default="", max_length=512)
    translated_description: str = Field(default="", max_length=2000)
    evidence: str = Field(min_length=1, max_length=2000)
    platforms: dict[str, str] = Field(default_factory=dict)


class SelectionError(ValueError):
    """A metadata validation message that contains no model-generated text."""


def _work_id(source, value):
    value = str(value or "").strip().lower()
    return value.removeprefix("v") if source in {"vndb", "vndb_kana"} else value


def _anchor_matches(result, saved_ids):
    matches = []
    for source, candidate in {**result.external_ids, result.source_name: result.source_id}.items():
        key = "vndb" if source == "vndb_kana" else source
        saved = saved_ids.get(f"{key}_id")
        if saved and candidate:
            matches.append(_work_id(source, candidate) == _work_id(source, saved))
    return matches


def anchor_conflict_reason(result, saved_ids):
    conflicts = []
    for source, value in {**result.external_ids, result.source_name: result.source_id}.items():
        key = 'vndb' if source == 'vndb_kana' else source
        saved = saved_ids.get(f'{key}_id')
        if saved and value and _work_id(key, saved) != _work_id(key, value):
            conflicts.append(key)
    return '候选作品与已保存的作品 ID 冲突（' + '、'.join(conflicts) + '），保留原绑定'


def _same_edition_titles(primary, alternate, ambiguous):
    left = {key for t in primary['edition_titles'] for key in _title_keys(t)}
    right = {key for t in alternate['edition_titles'] for key in _title_keys(t)}
    if {m for k in left for m in _edition_markers(k)} != {m for k in right for m in _edition_markers(k)}:
        return False
    shared = (left & right) - ambiguous
    # If only the series name agrees, one catalog may describe the base game
    # and the other a qualified release. Neither can supply aliases for the other.
    return any(not any(k.startswith(s) for k in left.symmetric_difference(right)) for s in shared)


class Catalog:
    def __init__(self, config, actor_id, runtime):
        self.scrapers = _build_scrapers(config, hikarinagi_user_id=actor_id)
        self.runtime = runtime
        self.results = []
        self.queries = {}
        self.inspected = set()
        self.config = config
        self.cover_checker = CoverChecker(config, runtime)
        self.cover_data = None
        self.cover_review = ""
        self.cover_checks = []
        self.artwork_conflict = ''
        self.primary_lookup_issue = ''
        self.cover_peers = []
        self.source_unavailable = False
        self.cover_decision = None

    async def close(self):
        try:
            for scraper in self.scrapers:
                await scraper.close()
        finally:
            await self.cover_checker.close()

    def describe(self, index, result):
        return {
            "candidate": index,
            "source": result.source_name,
            "id": result.source_id,
            "title": result.title,
            "aliases": result.aliases[:10],
            "developer": result.developer,
            "description": result.description[:1200],
            "external_ids": result.external_ids,
            "covers": [
                {
                    "index": i,
                    "metadata": (getattr(result, "cover_metadata", {}) or {}).get(
                        url, {}
                    ),
                }
                for i, url in enumerate(self.covers(result))
            ],
        }

    @staticmethod
    def covers(result):
        urls = list(
            dict.fromkeys([u for u in [result.cover_url, *result.cover_urls] if u])
        )[:12]
        # A source's portrait-first picker can fill all twelve slots before its first wide cover.
        if len(urls) == 12:
            for url, info in result.cover_metadata.items():
                if url not in urls and info.get("width", 0) > info.get("height", 0) > 0:
                    urls.append(url)
                    if len(urls) == 16:
                        break
        return urls

    def cover_target(self, result, urls, context):
        def names(work):
            return list(
                dict.fromkeys(
                    t[:512]
                    for t in [work.title, *work.cover_titles, *work.aliases]
                    if t
                )
            )[:64]

        others = [
            row
            for row in [*self.results, *self.cover_peers]
            if row.source_name == result.source_name
            and row.source_id != result.source_id
        ]
        other_titles = {key for row in others for t in names(row) for key in _title_keys(t)}
        other_urls = {url for row in others for url in self.covers(row)}
        titles = names(result)
        return {
            "game": context.get("game") or result.title,
            "titles": titles,
            "edition_titles": list(dict.fromkeys([result.title, *result.cover_titles]))[:64],
            "source": result.source_name,
            "source_id": result.source_id,
            "developer": result.developer,
            "release_date": result.release_date,
            "external_ids": result.external_ids,
            "saved_ids": context.get("saved_ids", {}),
            "ambiguous_titles": [t for t in titles if _title_keys(t) & other_titles],
            "cross_listed_covers": [
                i for i, url in enumerate(urls) if url in other_urls
            ],
        }

    async def bound_cover_sources(self, original, saved_ids, *, require_model=True):
        primary_ids = {f"{key}_id": value for key, value in original.external_ids.items()}
        primary_key = "vndb" if original.source_name == "vndb_kana" else original.source_name
        primary_ids[f"{primary_key}_id"] = original.source_id
        for scraper in self.scrapers:
            source = scraper.source_name
            if source == original.source_name:
                continue
            key = "vndb" if source == "vndb_kana" else source
            saved = _work_id(source, saved_ids.get(f"{key}_id"))
            if not re.fullmatch(r"[1-9][0-9]*", saved):
                continue
            try:
                await self.runtime.check(model=require_model)
            except AgentBudget:
                self.cover_checks.append({"source": source, "source_id": saved, "reason": "模型预算或配置已变化，停止补查"})
                return
            try:
                query = f"v{saved}" if key == "vndb" else saved
                rows = await asyncio.wait_for(stoppable_request(scraper.search(query)), timeout=35)
            except Exception as exc:
                self.source_unavailable = True
                self.cover_checks.append({"source": source, "source_id": saved,
                                          "reason": f"按作品 ID 读取来源失败：{type(exc).__name__}"})
                continue
            self.cover_peers.extend(row for row in rows if row.source_name == source and _work_id(source, row.source_id) != saved)
            for row in rows:
                if row.source_name != source or _work_id(source, row.source_id) != saved:
                    continue
                for ids in (saved_ids, primary_ids):
                    if not all(_anchor_matches(row, ids)):
                        self.cover_checks.append({'source': source, 'source_id': saved, 'reason': anchor_conflict_reason(row, ids)})
                        break
                else:
                    yield row
                break
            else:
                self.cover_checks.append({"source": source, "source_id": saved, "reason": "来源没有返回该作品 ID 的匹配记录"})

    async def choose_cover(self, original, context):
        stored = {k: v for k, v in context.get('saved_ids', {}).items() if v}
        matches = _anchor_matches(original, stored)
        if not all(matches):
            return CoverDecision(reason=anchor_conflict_reason(original, stored))

        lookup_ids = dict(stored)
        can_lookup = bool(matches) or (not stored and bool(original.source_id))
        if can_lookup:
            # Only the selected scraper record supplies new lookup hints. They are
            # not saved bindings and a secondary catalog must confirm the edition.
            for source, ident in {**original.external_ids, original.source_name: original.source_id}.items():
                key = 'vndb' if source == 'vndb_kana' else source
                if key in {'vndb', 'bangumi', 'steam', 'nextmoe', 'hikarinagi'} and re.fullmatch('[1-9][0-9]*', _work_id(key, ident)):
                    lookup_ids.setdefault(f'{key}_id', str(ident))

        primary = self.cover_target(original, self.covers(original), {**context, 'saved_ids': lookup_ids})
        assessments = {}
        alternatives = []
        remaining = self.bound_cover_sources(original, lookup_ids)
        recorded_scope = False

        async def bound_sources():
            nonlocal recorded_scope
            if not can_lookup:
                return
            if not recorded_scope:
                recorded_scope = True
                enabled = {'vndb' if s.source_name == 'vndb_kana' else s.source_name for s in self.scrapers}
                primary_source = 'vndb' if original.source_name == 'vndb_kana' else original.source_name
                for source in ('vndb', 'bangumi', 'steam', 'nextmoe', 'hikarinagi'):
                    saved = _work_id(source, lookup_ids.get(f'{source}_id'))
                    if source != primary_source and re.fullmatch(r'[1-9][0-9]*', saved) and source not in enabled:
                        self.cover_checks.append({'source': source, 'source_id': saved, 'reason': '来源未启用，未补查'})
            for work in alternatives:
                yield work
            async for work in remaining:
                source = 'vndb' if work.source_name == 'vndb_kana' else work.source_name
                if not stored.get(f'{source}_id') and not alternate_target(work)[1]:
                    self.cover_checks.append({'source': work.source_name, 'source_id': work.source_id,
                                              'reason': '本轮候选提供的外部 ID 未获得同版本题名印证，未采用'})
                    continue
                alternatives.append(work)
                yield work

        def alternate_target(work):
            target = self.cover_target(work, self.covers(work), context)
            target['primary_work'] = primary
            all_titles = list(dict.fromkeys(primary['titles'] + target['titles']))
            peers = [peer for peer in [*self.results, *self.cover_peers]
                     if ((peer.source_name == original.source_name and peer.source_id != original.source_id)
                         or (peer.source_name == work.source_name and peer.source_id != work.source_id))]
            peer_keys = {k for p in peers for t in [p.title, *p.cover_titles, *p.aliases] for k in _title_keys(t)}
            target['ambiguous_titles'] = [t for t in all_titles if _title_keys(t) & peer_keys]
            same_edition = _same_edition_titles(primary, target, peer_keys)
            target['titles'] = all_titles if same_edition else primary['titles']
            target['edition_titles'] = primary['edition_titles'] + (target['edition_titles'] if same_edition else [])
            return target, same_edition

        async def corroborate():
            evidence = []
            async for work in bound_sources():
                target, same_edition = alternate_target(work)
                if same_edition:
                    evidence.append((work.source_name, work.source_id, cover_title_index(target)))
            return evidence

        async def inspect(work, preferred=None):
            urls = self.covers(work)
            target = primary
            metadata = work.cover_metadata
            if work is not original:
                target, same_edition = alternate_target(work)
                if not same_edition:
                    metadata = {url: {"language": value.get("language")} for url, value in metadata.items()}
            if urls and self.runtime.settings.vision and getattr(self.runtime, 'session', None) is not None:
                if getattr(self.runtime, 'cover_history', None) is None:
                    self.runtime.cover_history = await CoverHistory.load(self.runtime.session, self.runtime.job.id)
                self.cover_checker.history = self.runtime.cover_history
            decision = await self.cover_checker.choose(urls, metadata, preferred, target=target, assessments=assessments,
                                                       corroborate=corroborate if work is original else None)
            decision.source, decision.source_id = work.source_name, work.source_id
            for check in decision.checks or [{"reason": decision.reason}]:
                self.cover_checks.append({**check, "source": work.source_name, "source_id": work.source_id})
            return decision

        best = await inspect(original, self.selection.cover)
        if best.asset is None and self.primary_lookup_issue:
            best.reason = self.primary_lookup_issue
        failures = [f'{original.source_name}: {best.reason}'] if best.reason else []
        if self.runtime.settings.vision and can_lookup and best.priority > 0:
            async for work in bound_sources():
                candidate = await inspect(work)
                if candidate.reason:
                    failures.append(f'{work.source_name}: {candidate.reason}')
                if candidate.priority < best.priority:
                    best = candidate
                if best.priority == 0:
                    break
        if best.asset is None and failures:
            best.reason = '；'.join(failures)
        best.bindings = {key: _work_id(key.removesuffix('_id'), v) for key, v in lookup_ids.items()}
        best.edition_title = original.title
        return best

    async def bound_artwork(self, source, saved_ids, *, cover_title=None):
        """Reload the selected edition without running metadata selection or writing text."""
        key = 'vndb' if source == 'vndb_kana' else source
        saved = _work_id(key, saved_ids.get(f'{key}_id'))
        if not re.fullmatch(r'[1-9][0-9]*', saved):
            return None
        for scraper in self.scrapers:
            if scraper.source_name != source:
                continue
            await self.runtime.check()
            try:
                rows = await asyncio.wait_for(stoppable_request(scraper.search(f'v{saved}' if key == 'vndb' else saved)), timeout=35)
            except (httpx.HTTPError, OSError, asyncio.TimeoutError, ValueError) as exc:
                self.source_unavailable = True
                self.primary_lookup_issue = f'读取已绑定来源失败：{type(exc).__name__}'
                continue
            self.results.extend(rows)
            for row in rows:
                if row.source_name == source and _work_id(source, row.source_id) == saved:
                    if not all(_anchor_matches(row, saved_ids)):
                        self.artwork_conflict = anchor_conflict_reason(row, saved_ids)
                        self.cover_checks.append({'source': source, 'source_id': saved, 'reason': self.artwork_conflict})
                        return None
                    self.selection = Selection(candidate=self.results.index(row), evidence='按已核实的作品 ID 补查图片')
                    return row
        if cover_title:
            # The prior metadata result proves the primary identity, not any artwork.
            original = ScraperResult(title=cover_title, source_name=source, source_id=saved)
            self.selection = Selection(candidate=len(self.results), evidence='主来源未返回条目，以已核验的版本补查封面')
            self.results.append(original)
            if not self.primary_lookup_issue:
                enabled = any(s.source_name == source for s in self.scrapers)
                self.primary_lookup_issue = '主来源没有返回该作品 ID 的记录' if enabled else '主来源未启用'
            self.cover_checks.append({'source': source, 'source_id': saved, 'reason': self.primary_lookup_issue})
            return original
        return None

    async def search(self, args):
        query = str(args.get("query", ""))[:256].strip()
        source = args.get("source")
        if not query:
            return {"error": "Query is required"}
        key = (query, source)
        if key in self.queries:
            return self.queries[key]
        found = []
        for scraper in self.scrapers:
            if source and scraper.source_name != source:
                continue
            await self.runtime.check()
            try:
                rows = await asyncio.wait_for(stoppable_request(scraper.search(query)), timeout=35)
            except Exception:
                continue
            for result in rows[:5]:
                result.source_name = scraper.source_name
                if not result.source_id:
                    continue
                index = len(self.results)
                self.results.append(result)
                found.append(self.describe(index, result))
        answer = {
            "candidates": found,
            "source_order": [s.source_name for s in self.scrapers],
        }
        self.queries[key] = answer
        return answer

    async def inspect_covers(self, args):
        if not self.runtime.settings.vision:
            return {
                "error": "Image input disabled; use verified cover metadata or preserve existing cover"
            }
        index = args.get("candidate")
        if type(index) is not int or not 0 <= index < len(self.results):
            return {"error": "Unknown candidate"}
        urls = self.covers(self.results[index])
        images, indexes, dimensions = [], [], []
        for i in args.get("covers", [])[:4]:
            if type(i) is not int or not 0 <= i < len(urls):
                continue
            await self.runtime.check()
            asset = await self.cover_checker.load(urls[i])
            if asset is None:
                continue
            images.append(asset.preview.uri)
            indexes.append(i)
            dimensions.append(
                {
                    "cover": i,
                    "width": asset.preview.width,
                    "height": asset.preview.height,
                }
            )
            self.inspected.add((index, i))
        return {
            "candidate": index,
            "covers": indexes,
            "dimensions": dimensions,
            "_images": images,
        }

    def tools(self):
        return {
            "search": (
                tool_spec(
                    "search",
                    "Search enabled sources in configured order; returns real candidates",
                    object_schema(
                        {"query": {"type": "string"}, "source": {"type": "string"}},
                        ["query"],
                    ),
                ),
                self.search,
            ),
            "inspect_covers": (
                tool_spec(
                    "inspect_covers",
                    "Inspect actual cover images for a verified candidate",
                    object_schema(
                        {
                            "candidate": {"type": "integer"},
                            "covers": {
                                "type": "array",
                                "items": {"type": "integer"},
                                "maxItems": 4,
                            },
                        }
                    ),
                ),
                self.inspect_covers,
            ),
        }

    def selected(self, data):
        if not self.results:
            raise SelectionError('作品识别未取得资料源候选，无法确认绑定；未进入封面选择')
        try:
            selection = Selection.model_validate(data)
        except ValidationError:
            raise SelectionError('作品选择缺少有效候选编号或匹配依据；未进入封面选择') from None
        self.selection = selection
        if selection.candidate >= len(self.results):
            raise SelectionError('模型选择的作品编号不在本次资料源候选中；未进入封面选择')
        result = dataclasses.replace(self.results[selection.candidate])
        if selection.title and selection.title in [result.title, *result.aliases]:
            result.title = selection.title
        if (
            selection.translated_description
            and self.runtime.settings.translate_description
        ):
            result.description = selection.translated_description
        urls = self.covers(result)
        if selection.cover is not None:
            if selection.cover >= len(urls):
                raise SelectionError('模型推荐的封面编号不属于已选作品')
            result.cover_url = urls[selection.cover]
            if self.runtime.settings.cover_language == "zh":
                metadata = result.cover_metadata.get(result.cover_url, {})
                language = str(metadata.get("language") or "").lower()
                if (
                    language
                    not in {
                        "zh",
                        "zh-cn",
                        "zh-tw",
                        "zh-hans",
                        "zh-hant",
                        "chs",
                        "cht",
                        "中文",
                        "简体中文",
                        "繁体中文",
                    }
                    and (selection.candidate, selection.cover) not in self.inspected
                ):
                    if self.runtime.settings.cover_fallback in {"keep", "review"}:
                        result.cover_url = ""
        elif self.runtime.settings.cover_fallback in {"keep", "review"}:
            result.cover_url = ""
        return result, selection.evidence


async def select_metadata(runtime, catalog, context):
    preferences = runtime.settings.model_dump(
        include={
            "cover_language",
            "cover_fallback",
            "portrait",
            "high_resolution",
            "name_language",
            "translate_description",
            "preferences",
        }
    )
    data = await runtime.reason(
        "metadata",
        {
            **context,
            "preferences": preferences,
            "sources": [s.source_name for s in catalog.scrapers],
        },
        Selection.model_json_schema(),
        catalog.tools(),
    )
    result, evidence = catalog.selected(data)
    if not context.get("replace_cover", True):
        result.cover_url = ""
    elif runtime.settings.portrait:
        original = catalog.results[catalog.selection.candidate]
        decision = await catalog.choose_cover(original, context)
        catalog.cover_decision = decision
        catalog.cover_review = decision.reason
        result.cover_url = decision.asset.url if decision.asset else ""
        catalog.cover_data = decision.asset.data if decision.asset else None
    return result, evidence
