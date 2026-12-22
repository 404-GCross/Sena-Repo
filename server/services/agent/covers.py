from __future__ import annotations

import asyncio
import re
import unicodedata
from collections import OrderedDict
from dataclasses import dataclass, field
from typing import Annotated, Literal, NamedTuple

import httpx
from pydantic import BaseModel, ConfigDict, Field

from services.agent.images import ImagePreview, image_preview, remote_image_bytes
from services.agent.providers import ModelError
from services.scraper.base import title_search_key
from utils.log_redaction import redact_text

LEGACY_IMAGE_POLICY = "work-edition-cover-v3"
PREVIOUS_COVER_POLICY_VERSION = "work-edition-cover-v5"
COVER_POLICY_VERSION = "work-edition-cover-v6"
CHINESE_LANGUAGES = {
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


class CoverAssessment(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)
    cover: int = Field(ge=0, strict=True)
    layout: Literal[
        "single_cover",
        "stacked",
        "collage",
        "screenshot",
        "packaging",
        "other",
        "unknown",
    ]
    language: Literal["zh", "other", "unknown"]
    identity: Literal["match", "mismatch", "unknown"]
    basis: Literal["visible_title", "official_asset", "none"]
    visible_title: str = Field(max_length=512)
    subtitle: str = Field(default="", max_length=256)
    edition: str = Field(default="", max_length=128)
    other_titles: list[Annotated[str, Field(min_length=1, max_length=512)]] = Field(default_factory=list, max_length=4)
    reason: str = Field(min_length=1, max_length=240)


class CoverAssessments(BaseModel):
    model_config = ConfigDict(extra="forbid")
    covers: list[CoverAssessment] = Field(min_length=1, max_length=4)


@dataclass(frozen=True)
class CoverAsset:
    url: str
    data: bytes
    preview: ImagePreview


@dataclass
class CoverDecision:
    asset: CoverAsset | None = None
    selected: int | None = None
    selection_reason: str = ""
    reason: str = ""
    checks: list[dict] = field(default_factory=list)
    priority: int = 4
    source: str = ""
    source_id: str = ""
    bindings: dict = field(default_factory=dict)
    edition_title: str = ""


def _cover_key(text):
    text = unicodedata.normalize('NFKC', text).casefold()
    # Preserve the edition marker when a logo uses its English spelling.
    text = re.sub(r'リメイク|重[制製]版', 'remake', text)
    text = re.sub(r'(\d+)\s*(?:周年\s*(?:纪念|記念|紀念)?\s*版|(?:st|nd|rd|th)\s+anniversary\s+edition)\b',
                  r'\1anniversaryedition', text)
    text = re.sub(r'(?<=[a-z])\s*×\s*(?=[a-z])', 'x', text)
    return title_search_key(text)


def _title_keys(title: str) -> set[str]:
    keys = {_cover_key(title)} - {""}
    text = unicodedata.normalize("NFKC", title)
    # D.C. II ~Da Capo II~ repeats the initials and numeral, not an edition subtitle.
    match = re.search(
        r"\b(?P<initials>(?:[a-z]\.){2,})\s*(?P<number>[ivx]+|[0-9]+)?\s*"
        r"[~〜](?P<words>[a-z ]+?)(?P<repeat>[ivx]+|[0-9]+)?[~〜]", text, re.I,
    )
    if match:
        initials = "".join(word[0] for word in match["words"].split())
        number = match["number"] or ""
        if (title_search_key(match["initials"]) == initials.casefold()
                and number.casefold() == (match["repeat"] or "").casefold()):
            short = text[:match.start()] + match["initials"] + number + text[match.end():]
            keys.add(_cover_key(short))
    return keys


class TitleEvidence(NamedTuple):
    aliases: dict[str, str]
    ambiguous: set[str]
    anchors: set[str]
    subtitles: dict[str, str]
    series: dict[str, str]


def _match_printed_title(text, evidence):
    aliases, ambiguous, anchors, subtitles, _ = evidence
    key = _cover_key(text)
    if key in ambiguous:
        return []
    if key in aliases:
        return [aliases[key]]
    # Transcriptions from older models can contain the whole logo as a single field.
    for first, alias in aliases.items():
        if not key.startswith(first) or not any(c.isalpha() for c in first):
            continue
        tail = key[len(first):]
        if not tail:
            continue
        # Remove a repeated printed suffix only after matching a complete known title,
        # and only at an actual field/word boundary (never strip a sequel number).
        if first.endswith(tail) and sum(c.isalpha() for c in tail) >= 2 and not re.fullmatch('[ivxlcdm]+', tail):
            if any(_cover_key(text[:m.start()]) == first and _already_printed(text[:m.start()], text[m.end():])
                   for m in re.finditer(r'[\s~〜:：—–-]+', text)):
                return [alias]
        # Every part of the remaining text must be attested for this work. In
        # particular an unknown tagline or a bare "Plus" is not corroboration.
        if (first in anchors or tail in anchors) and _qualifies_as_parallel_title(tail, aliases):
            return [alias, aliases[tail]]
        if first not in anchors:
            continue
        if tail in subtitles:
            return [alias, subtitles[tail]]
        for fragment in re.finditer(r'[,，;；]', text):
            left = _cover_key(text[:fragment.start()])[len(first):]
            right = _cover_key(text[fragment.end():])
            if left + right == tail and all(_qualifies_as_parallel_title(k, aliases) for k in (left, right)):
                return [alias, aliases[left], aliases[right]]
    return []


def _qualifies_as_parallel_title(key, aliases):
    return (key in aliases and sum(c.isalpha() for c in key) >= 3 and
            key not in {'plus', 'edition', 'hd', 'remake', 'extendededition', 'fandisc', 'fandisk',
                        'completeedition', 'anniversaryedition', 'soundtrack', 'afterstory'})


def _edition_markers(key):
    markers = {word for word in ('remake', 'edition', 'extendededition', 'completeedition', 'plus') if key.endswith(word)}
    markers.update(re.findall(r'\d+anniversaryedition', key))
    if re.search('fandis[ck]|ファンディスク|ファンデ[ィイ]スク|fd$', key):
        markers.add('fandisc')
    if re.search('soundtrack|音楽全集|原声带|原聲帶', key):
        markers.add('soundtrack')
    if re.search('collection|合集|合輯|セット版', key):
        markers.add('collection')
    if re.search('remaster|リマスター', key):
        markers.add('remaster')
    return markers


def _safe_title(text):
    return redact_text(re.sub(r'https?://\S+', '[链接]', text, flags=re.I), limit=512)


def _numbers(text):
    return set(re.findall(r'\d+|(?<![a-z])[ivxlcdm]+(?![a-z])', unicodedata.normalize('NFKC', text).casefold()))


def _already_printed(main, part):
    key = _cover_key(part)
    if not key or not _cover_key(main).endswith(key):
        return False
    text = unicodedata.normalize('NFKC', main)
    for start in range(len(text)):
        if start and text[start - 1].isalnum() and text[start - 1].isascii() and text[start].isascii():
            continue
        if _cover_key(text[start:]) == key:
            return True
    return False


def cover_title_index(target):
    ambiguous = {key for title in target['ambiguous_titles'] for key in _title_keys(title)}
    official = target.get('edition_titles', target['titles'])
    anchors = {k for t in official for k in _title_keys(t)} - ambiguous
    markers = {marker for k in anchors for marker in _edition_markers(k)}
    aliases = {}
    for title in target['titles']:
        for key in _title_keys(title):
            if key not in ambiguous and not (_edition_markers(key) - markers):
                aliases[key] = title
    for key in list(aliases):
        if any(full.startswith(key) and full != key and
               (_edition_markers(full) - _edition_markers(key) or re.fullmatch(r'(?:\d+|[ivxlcdm]+)', full[len(key):]))
               for full in anchors):
            ambiguous.add(key)
            del aliases[key]
    anchors.difference_update(ambiguous)
    subtitles = {}
    for title in official:
        if not (_title_keys(title) & anchors):
            continue
        for sep in re.finditer(r'\s[-–—]|[~〜～:：]', title):
            tail = _cover_key(title[sep.end():])
            if len(tail) >= 4 and tail not in ambiguous:
                subtitles[tail] = title
    series = {}
    for title in aliases.values():
        for sep in re.finditer(r'[:：~〜～(（]|\s[-–—]|\s+(?=(?:FD|After Stor(?:y|ies)|Fine Days)\b)', title, re.I):
            base, suffix = _cover_key(title[:sep.start()]), _cover_key(title[sep.end():])
            if len(base) >= 2 and suffix and base != _cover_key(title):
                series[base] = title
    return TitleEvidence(aliases, ambiguous, anchors, subtitles, series)


def _identity_check(item, titles, official):
    main = item.visible_title
    for part in (item.subtitle, item.edition):
        if part and not _already_printed(main, part):
            main = f'{main} {part}'.strip()
    printed = [main, *item.other_titles]
    matches = [_match_printed_title(text, titles) for text in printed]
    if item.edition and matches[0] and not any(_already_printed(title, item.edition) for title in matches[0]):
        matches[0] = []
    if matches[0]:
        for i, text in enumerate(item.other_titles, 1):
            key = _cover_key(text)
            if not matches[i] and key not in titles.ambiguous and key in titles.subtitles:
                matches[i] = [titles.subtitles[key]]
    # A series logo may accompany an independently verified edition, but a
    # prefix of an unknown title (or a bare series logo) is never edition proof.
    edition_lines = []
    for text, group in zip(printed, matches):
        if not group or _cover_key(text) in titles.series:
            continue
        if any(_cover_key(t) in titles.anchors and _cover_key(t) not in titles.series for t in group):
            edition_lines.append(text)
        elif text == main and any(part and _cover_key(part) != _cover_key(item.visible_title)
                                   and any(_already_printed(titles.aliases[k], part) for k in titles.anchors)
                                   for part in (item.subtitle, item.edition)):
            edition_lines.append(text)
    edition_numbers = {n for k in titles.anchors for n in _numbers(titles.aliases[k])}
    series_lines = []
    unresolved = []
    for i, (text, group) in enumerate(zip(printed, matches)):
        if group:
            continue
        if (edition_lines and _cover_key(text) in titles.series and not _edition_markers(_cover_key(text))
                and _numbers(text) <= edition_numbers
                and (i != 0 or not (item.edition or item.subtitle))):
            series_lines.append(text)
        else:
            unresolved.append(text)
    supported = not unresolved and (bool(edition_lines) or all(matches) and
                                     any(_cover_key(t) not in titles.series for t in printed))
    if item.basis == "official_asset":
        has_evidence = official and (not any(t.strip() for t in printed) or supported)
    else:
        has_evidence = item.basis == "visible_title" and supported
    verified = item.identity == "match" and has_evidence
    check = item.model_dump(include={"layout", "language", "identity", "basis"})
    check.update(
        reason=_safe_title(item.reason)[:240],
        visible_title=_safe_title(item.visible_title), subtitle=_safe_title(item.subtitle), edition=_safe_title(item.edition),
        other_titles=[_safe_title(t) for t in item.other_titles],
        printed_titles=[_safe_title(t) for t in printed if t],
        matched_titles=[_safe_title(t) for group in matches for t in group],
        edition_lines=[_safe_title(t) for t in edition_lines],
        series_lines=[_safe_title(t) for t in series_lines],
        unresolved_lines=[_safe_title(t) for t in unresolved if t],
        identity_verified=verified,
    )
    if verified and series_lines:
        check['reason'] += '；版本依据：' + ' / '.join(check['edition_lines']) + '；系列标识：' + ' / '.join(check['series_lines'])
    if item.layout != "single_cover":
        check["rejection"] = "不是完整单张正封面"
    elif item.identity != "match":
        check["rejection"] = "作品或版本不符" if item.identity == "mismatch" else "作品或版本归属不明"
    elif not verified:
        check["rejection"] = "图上完整标题未匹配到无歧义的作品和版本别名" if item.basis == "visible_title" else "缺少可信的版本绑定"
        if check['unresolved_lines']:
            check['rejection'] += '：' + ' / '.join(check['unresolved_lines'])[:240]
        extra_markers = {m for text in unresolved for m in _edition_markers(_cover_key(text))}
        if extra_markers - {m for k in titles.anchors for m in _edition_markers(k)}:
            check['edition_conflict'] = True
            check['rejection'] = '图上有与目标不符的版本标记：' + ' / '.join(check['unresolved_lines'])[:240]
    return check


def _same_art(a: ImagePreview, b: ImagePreview) -> bool:
    if abs(a.width * b.height / (a.height * b.width) - 1) > 0.025:
        return False
    differences = [abs(x - y) for x, y in zip(a.thumbnail, b.thumbnail)]
    return max(differences) <= 28 and sum(differences) <= 4 * len(differences)


class CoverChecker:
    def __init__(self, config, runtime):
        self.config = config
        self.runtime = runtime
        self.assets = OrderedDict()
        self.history = None
        self.unavailable = False
        self.client = None

    async def close(self):
        if self.client is not None:
            await self.client.aclose()
        self.assets.clear()

    async def load(self, url):
        if url in self.assets:
            self.assets.move_to_end(url)
            return self.assets[url]
        if self.client is None:
            self.client = httpx.AsyncClient(
                timeout=30, proxy=self.config.proxy or None, trust_env=False
            )
        try:
            data = await asyncio.wait_for(
                remote_image_bytes(self.client, url), timeout=45
            )
            preview = await asyncio.to_thread(image_preview, data)
            asset = CoverAsset(url, data, preview)
        except (
            OSError,
            ValueError,
            SyntaxError,
            EOFError,
            httpx.HTTPError,
            asyncio.TimeoutError,
        ):
            self.unavailable = True
            asset = None
        if len(self.assets) >= 12:
            self.assets.popitem(last=False)
        self.assets[url] = asset
        return asset

    async def _assess_batch(self, batch, target, official_urls, assessments):
        keys = {i: (asset.preview.digest, asset.url in official_urls) for i, asset in batch.items()}
        pending = {}
        for i, key in keys.items():
            if key not in assessments:
                prior = assessments.get((key[0], not key[1]))
                if prior and prior.basis == 'visible_title' and prior.identity == 'match':
                    assessments[key] = prior
                else:
                    pending.setdefault(key, i)
        if pending:
            indexes = list(pending.values())
            await self.runtime.check(model=True)
            data = await self.runtime.reason(
                "cover_quality",
                {"target": target, "covers": [
                    {"cover": i, "width": batch[i].preview.width, "height": batch[i].preview.height,
                     "official_for_target": batch[i].url in official_urls} for i in indexes
                ]},
                CoverAssessments.model_json_schema(),
                images=[batch[i].preview.uri for i in indexes],
            )
            result = CoverAssessments.model_validate(data)
            if len(result.covers) != len(indexes) or {item.cover for item in result.covers} != set(indexes):
                raise ValueError("Unverified cover indexes")
            assessments.update((keys[item.cover], item) for item in result.covers)
        return {i: assessments[key] for i, key in keys.items()}

    async def _review_candidates(self, batch, target, titles, official_urls, assessments, isolated_assessments):
        checks, trace, verdicts = {}, {}, {}
        fresh, isolated = {}, []
        failure = ''
        for index, asset in batch.items():
            prior, audit = (self.history.resolve(target, titles, index, asset.preview, asset.url in official_urls)
                            if self.history else (None, None))
            if audit:
                trace[index] = audit
            if prior:
                checks[index] = prior
            elif audit:
                isolated.append({index: asset})
            else:
                fresh[index] = asset
        for group in [*isolated, fresh]:
            if not group:
                continue
            try:
                cache = assessments if group is fresh else isolated_assessments
                verdicts.update(await self._assess_batch(group, target, official_urls, cache))
                continue
            except ModelError as exc:
                failure = redact_text(exc, limit=240)
            except ValueError:
                failure = '模型未给出与候选对应的有效归属和构图结论'
            for index in group:
                checks[index] = {'reason': failure, 'rejection': '视觉复核未完成'}
        for index, item in verdicts.items():
            checks[index] = _identity_check(item, titles, batch[index].url in official_urls)
        return checks, verdicts, trace, failure

    async def _review_title(self, index, asset, target, titles, official_urls, cache, first):
        original = first['printed_titles']
        anchors = [titles.aliases[k] for k in titles.anchors if k in titles.aliases]
        markers = {m for text in original for m in _edition_markers(_cover_key(text))}
        numbers = {n for text in original for n in _numbers(text)}
        if (first.get('edition_conflict') or index in target.get('cross_listed_covers', [])
                or numbers - {n for t in anchors for n in _numbers(t)}
                or markers - {m for t in anchors for m in _edition_markers(_cover_key(t))}):
            return first
        detail = {'first_rejection': first['rejection'], 'first_titles': original}
        try:
            reply = await self._assess_batch({index: asset}, {**target, 'independent_transcription': True}, official_urls, cache)
            item = reply[index]
            check = _identity_check(item, titles, False)
        except (ValueError, ModelError):
            return {**first, **detail, 'rejection': '视觉复核未完成'}
        printed = check['printed_titles']
        if not check.get('rejection') and (item.basis != 'visible_title'
                or numbers - {n for text in printed for n in _numbers(text)}
                or markers - {m for text in printed for m in _edition_markers(_cover_key(text))}):
            check['rejection'] = '单图复核未能印证原图的版本标记'
        check['reason'] += '；单图复核：' + first['rejection']
        return {**check, **detail}

    async def choose(self, urls, metadata, preferred=None, *, target, assessments=None, corroborate=None):
        decision = CoverDecision()
        settings = self.runtime.settings
        if not settings.vision:
            decision.reason = "未开启图片分析，无法确认单张正封面，已保留现有封面"
            return decision
        if not urls:
            decision.reason = "来源没有封面候选，已保留现有封面"
            return decision
        order = list(range(len(urls)))
        if preferred in order:
            order.remove(preferred)
            order.insert(0, preferred)
        accepted = []
        titles = cover_title_index(target)
        extra = None
        isolated_assessments = {}
        if assessments is None:
            assessments = {}
        official_urls = {
            url
            for url in urls
            if target["source_id"]
            and metadata.get(url, {}).get("official_work_id") == target["source_id"]
        }
        incomplete = ""
        for start in range(0, len(order), 4):
            try:
                await self.runtime.check()
                batch = {}
                for index in order[start : start + 4]:
                    asset = await self.load(urls[index])
                    if asset is None:
                        decision.checks.append(
                            {
                                "cover": index,
                                "layout": "unknown",
                                "reason": "图片无法读取或超出分析限制",
                            }
                        )
                    elif asset.preview.height == asset.preview.width:
                        decision.checks.append(
                            {
                                "cover": index,
                                "layout": "other",
                                "reason": "正方形图片，不是竖版或横版封面",
                                "width": asset.preview.width,
                                "height": asset.preview.height,
                            }
                        )
                    else:
                        batch[index] = asset
                if not batch:
                    continue
                checks, verdicts, trace, failure = await self._review_candidates(
                    batch, target, titles, official_urls, assessments, isolated_assessments)
                incomplete = failure or incomplete
                for index, asset in batch.items():
                    audit = trace.get(index, {})
                    item = verdicts.get(index)
                    check = checks[index]
                    if (item and corroborate and item.layout == 'single_cover' and item.identity == 'match'
                            and item.basis == 'visible_title' and not check['identity_verified']):
                        if extra is None:
                            extra = await corroborate()
                        for source, source_id, evidence_titles in extra:
                            verified = _identity_check(item, evidence_titles, False)
                            if verified['identity_verified']:
                                check = {**verified, 'title_evidence_source': source, 'title_evidence_id': source_id}
                                check['reason'] += f"；题名经 {source} #{source_id} 补证：" + ' / '.join(check['matched_titles'])[:240]
                                break
                    if (not audit and item and item.layout == 'single_cover' and item.identity == 'match'
                            and item.basis == 'visible_title' and not check['identity_verified']):
                        check = await self._review_title(index, asset, target, titles, official_urls, isolated_assessments, check)
                    check.update(audit)
                    if audit.get('conflict_job') and 'rejection' not in check:
                        old_text = [_cover_key(t) for t in audit['conflict_titles']]
                        qualifier = _cover_key(item.edition or item.subtitle)
                        specific = qualifier and old_text and all(qualifier not in t for t in old_text)
                        if not (check['edition_lines'] and (asset.url in official_urls or specific)):
                            check['rejection'] = '单图复核没有提供能区分历史冲突版本的版名或官方封面依据'
                    if audit.get('history_review'):
                        check['reason'] += f"；单图复核任务 #{audit['history_job']} 的记录：{audit['history_review']}"
                    elif audit.get('history_reused'):
                        check['reason'] += f"（任务 #{audit['history_job']}）"
                    check.update(
                        cover=index,
                        width=asset.preview.width,
                        height=asset.preview.height,
                        sha256=asset.preview.digest,
                    )
                    decision.checks.append(check)
                    if "rejection" in check:
                        continue
                    source_language = str(
                        metadata.get(asset.url, {}).get("language") or ""
                    ).lower()
                    chinese = check['language'] == "zh" or (
                        check['language'] == "unknown"
                        and source_language in CHINESE_LANGUAGES
                    )
                    if settings.cover_language == "zh" and not chinese and settings.cover_fallback != "original":
                        check["rejection"] = "语言策略不允许非中文封面回退"
                        continue
                    rank = 2 if asset.preview.width > asset.preview.height else 0
                    if settings.cover_language == "zh" and not chinese:
                        rank += 1
                    accepted.append((index, rank, asset))
                if (
                    accepted
                    and not settings.high_resolution
                    and any(row[1] == 0 for row in accepted)
                ):
                    break
                if failure and not self.history:
                    break
            except ModelError as exc:
                incomplete = redact_text(exc, limit=240)
                break
            except ValueError:
                incomplete = "模型未给出与候选对应的有效归属和构图结论"
                break
        if accepted:
            decision.priority = min(row[1] for row in accepted)
            accepted = [row for row in accepted if row[1] == decision.priority]
            index, _, asset = min(
                accepted, key=lambda row: (row[0] != preferred, row[0])
            )
            why = (
                "采用已核实作品与版本的推荐封面"
                if index == preferred
                else "采用符合语言策略且已核实作品与版本的来源封面"
            )
            if settings.high_resolution:
                variants = [
                    row for row in accepted if _same_art(asset.preview, row[2].preview)
                ]
                larger = max(
                    variants,
                    key=lambda row: row[2].preview.width * row[2].preview.height,
                )
                if (
                    larger[2].preview.width * larger[2].preview.height
                    > asset.preview.width * asset.preview.height
                ):
                    index, _, asset = larger
                    why += "的同图高清版本"
            decision.selected, decision.asset, decision.selection_reason = (
                index,
                asset,
                why,
            )
            picked = next(c for c in decision.checks if c.get('cover') == index)
            if picked.get('history_reused'):
                decision.selection_reason += f"；已核对任务 #{picked['history_job']} 的同版同图记录"
            elif picked.get('history_review'):
                decision.selection_reason += f"；单图复核通过（原记录 #{picked['history_job']}）"
            if asset.preview.width > asset.preview.height:
                decision.selection_reason += "（横版回退）"
        else:
            if incomplete:
                decision.reason = f"封面构图校验未完成：{incomplete}；已保留现有封面"
            else:
                reasons = dict.fromkeys(c.get('rejection') or c.get('reason') for c in decision.checks)
                decision.reason = '封面候选未采用：' + '；'.join(filter(None, reasons))
        return decision
