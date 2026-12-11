"""Index prior cover decisions by catalog edition and original image bytes, once per job."""

import re
from dataclasses import dataclass, field

from pydantic import ValidationError
from sqlalchemy import select

from models.agent import AgentResult
from services.agent.covers import CoverAssessment, _already_printed, _cover_key, _identity_check, _safe_title, cover_title_index


@dataclass
class SavedCover:
    job: int
    title: str
    bindings: dict
    image_source: tuple
    check: dict
    conflict_job: int | None = None
    conflict_titles: tuple = ()
    disputed_editions: dict = field(default_factory=dict)


class CoverHistory:
    def __init__(self):
        self.saved = {}
        self.owners = {}

    @classmethod
    async def load(cls, session, before_job):
        history = cls()
        data = AgentResult.data
        decision = data['cover_decision']
        rows = await session.stream(select(
            AgentResult.job_id, data['source'].as_string(), data['name'].as_string(), decision, data['cover_checks'],
            AgentResult.status,
        ).where(AgentResult.job_id < before_job, decision['source_id'].as_string().is_not(None))
            .order_by(AgentResult.id).execution_options(yield_per=128))
        try:
            async for row in rows:
                history.observe(*row)
        finally:
            await rows.close()
        return history

    def observe(self, job, source, name, decision, checks, status='applied'):
        if not isinstance(source, str) or not source or not isinstance(decision, dict) or not decision.get('source_id'):
            return
        work_id = str(decision['source_id'])
        checks = [c for c in checks if isinstance(c, dict)] if isinstance(checks, list) else []
        sha = decision.get('saved_sha256')
        saved = decision.get('saved')
        if (status in {'applied', 'partial', 'cached'} and type(saved) is int and saved >= 0
                and decision.get('selected', saved) == saved and isinstance(sha, str) and re.fullmatch('[0-9a-f]{64}', sha)):
            selected = (decision.get('selected_source') or source, str(decision.get('selected_source_id') or work_id))
            proof = next((c for c in checks if c.get('sha256') == sha and c.get('cover') == saved
                          and (c.get('source') or source, str(c.get('source_id') or work_id)) == selected
                          and not c.get('rejection') and c.get('layout') == 'single_cover'
                          and c.get('identity_verified') is True and c.get('identity') == 'match'), {})
            title = decision.get('edition_title') or name
            bindings = decision.get('bindings') or {}
            if isinstance(title, str) and isinstance(bindings, dict):
                self.saved[source, work_id, sha] = SavedCover(job, title, bindings, selected, proof)
                if self.owners.setdefault((source, sha), work_id) != work_id:
                    self.owners[source, sha] = None

        # Conflicting candidates can occur in the very same result. Their list order
        # is a recommendation order, not the order in which evidence superseded itself.
        for check in checks:
            if not isinstance(check.get('sha256'), str):
                continue
            previous = self.saved.get((source, work_id, check['sha256']))
            if previous is None:
                continue
            if (check.get('identity') == 'mismatch' or check.get('layout') in
                    {'stacked', 'collage', 'screenshot', 'packaging', 'other'} or check.get('edition_conflict')):
                previous.conflict_job = job
                printed = check.get('printed_titles')
                previous.conflict_titles = tuple(_safe_title(t) for t in printed[:5] if isinstance(t, str)) if isinstance(printed, list) else ()
            elif isinstance(check.get('edition'), str) and check['edition'] and not check.get('identity_verified'):
                previous.disputed_editions[_safe_title(check['edition'])] = job

    def resolve(self, target, titles, index, preview, official):
        primary = target.get('primary_work', target)
        proof = self.saved.get((primary['source'], str(primary['source_id']), preview.digest))
        if proof is None:
            return None, None
        audit = {'history_job': proof.job}
        def review(reason):
            return None, {**audit, 'history_review': reason}

        if proof.conflict_job:
            audit['conflict_job'] = proof.conflict_job
            audit['conflict_titles'] = list(proof.conflict_titles)
            return review('有更新的错版或构图冲突记录')
        for edition, job in proof.disputed_editions.items():
            if not any(_already_printed(titles.aliases[k], edition) for k in titles.anchors):
                audit.update(conflict_job=job, conflict_titles=[edition])
                return review('后续记录读到了无法核实的其他版名')
        if self.owners[primary['source'], preview.digest] is None:
            return review('相同图片曾被保存到同来源的不同作品')
        if proof.image_source != (target['source'], str(target['source_id'])):
            return review('图片来源或来源作品 ID 已变化')
        bindings = {k: (str(v).lower().removeprefix('v') if k == 'vndb_id' else str(v))
                    for k, v in primary.get('saved_ids', {}).items() if v}
        if any(bindings.get(k) != v for k, v in proof.bindings.items()):
            return review('历史作品绑定与当前绑定不同')
        if index in target.get('cross_listed_covers', []):
            return review('同一候选也列在其他作品下')
        primary_titles = titles if primary is target else cover_title_index(primary)
        if _cover_key(proof.title) not in primary_titles.aliases:
            return review('当前版名不能印证历史目标')
        c = proof.check
        if not c:
            return review('旧记录只有写入结果，缺少正封和版本判定依据')
        if (c.get('width'), c.get('height')) != (preview.width, preview.height):
            return review('图片尺寸与历史记录不同')
        printed = c.get('printed_titles') or []
        matched = c.get('matched_titles')
        if not all(isinstance(group, list) and group and all(isinstance(t, str) for t in group) for group in (printed, matched)):
            return review('历史记录没有可核对的版名转录')
        try:
            item = CoverAssessment(cover=index, layout=c['layout'], identity=c['identity'], basis=c.get('basis'),
                                   language=c.get('language'), reason='按同一作品和原图 SHA-256 复用已写入的封面证据',
                                   visible_title=c.get('visible_title', printed[0]), subtitle=c.get('subtitle', ''),
                                   edition=c.get('edition', ''), other_titles=c.get('other_titles', printed[1:]))
        except (ValidationError, TypeError):
            return review('旧版转录不足以还原判定')
        verified = _identity_check(item, titles, official)
        historical_titles = {_cover_key(t) for t in matched}
        exact = {_cover_key(t) for t in verified['printed_titles']} & historical_titles & titles.aliases.keys()
        if not verified['identity_verified'] or not (verified['edition_lines'] or exact - titles.series.keys()):
            return review('旧转录不能唯一确认当前版本')
        return verified, {**audit, 'history_reused': True}
