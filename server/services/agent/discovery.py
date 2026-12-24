from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import posixpath
from collections import defaultdict
from pathlib import Path

from config import load_config
from models.agent import AgentResult
from models.file_source import FileSource
from models.game import Game, GameVersion
from pydantic import BaseModel, Field
from services.agent.game_scan import (
    ModelAttempts,
)
from services.agent.inventory import (
    game_discovery_files,
)
from services.agent.job_records import (
    collect_inventory,
    fallback_details,
    inspect_tool,
    record,
)
from services.agent.metadata import (
    Catalog,
    _anchor_matches,
)
from services.agent.providers import ModelError, tool_spec
from services.agent.runtime import (
    AgentStopped,
    object_schema,
)
from services.file_source import (
    adapter_from_source,
    canonical_source_path,
)
from services.importer import (
    guard_empty_root,
    import_from_root,
    scanner_ignore_paths,
)
from services.library_identity import (
    ID_FIELDS,
    matches_source_titles,
)
from services.scanner import (
    ArchiveFile,
    CompanyFolder,
    GameFolder,
    get_ignore_paths,
    scan_root,
    scan_source,
)
from sqlalchemy import select

logger = logging.getLogger(__name__)


class Group(BaseModel):
    candidate: int = Field(ge=0)
    files: list[int] = Field(min_length=1, max_length=100)
    evidence: str = Field(min_length=1, max_length=2000)


class Discovery(BaseModel):
    groups: list[Group] = Field(default_factory=list, max_length=40)


def discovery_batches(files):
    batches = defaultdict(list)
    for item in files:
        batches[posixpath.dirname(item['relative'])].append(item)
    for parent, siblings in batches.items():
        # Tool IDs are local to one prompt, not the traversal order of the entire library.
        siblings.sort(key=lambda entry: entry['relative'])
        yield parent, [dict(entry, id=index) for index, entry in enumerate(siblings)]


def discovery_digest(root, source_path, snapshot, settings, scrapers):
    inputs = settings.model_dump(include={'provider', 'protocol', 'base_url', 'model', 'preferences', 'vision',
                                          'remote_archive_mb', 'rounds'})
    return hashlib.sha256(json.dumps([
        'directory-v2', root.id, root.source_type, root.source_id, source_path,
        [[item[k] for k in ('relative', 'size', 'modified', 'archive')] for item in snapshot],
        inputs, [s.source_name for s in scrapers],
    ], sort_keys=True, ensure_ascii=False).encode()).hexdigest()


async def discover_root(runtime, root, preflight=None):
    session, config = runtime.session, load_config()
    source = await session.get(FileSource, root.source_id) if root.source_id else None
    ignored = await get_ignore_paths(session)
    source_path = root.source_path or root.path
    assigned, groups, existing = set(), [], {}
    identity_groups = {}
    known_identities = {}
    id_fields = {
        "steam": "steam_id",
        "vndb_kana": "vndb_id",
        "bangumi": "bangumi_id",
        "hikarinagi": "hikarinagi_id",
        "nextmoe": "nextmoe_id",
    }
    for saved in (
        await session.execute(
            select(Game).where(Game.root_id == root.id, Game.is_deleted.is_(False), Game.versions.any())
        )
    ).scalars():
        for provider, field in id_fields.items():
            if getattr(saved, field):
                identity = (provider, str(getattr(saved, field)))
                known_identities[identity] = (
                    saved.id if identity not in known_identities else None
                )
    known = (
        (
            await session.execute(
                select(GameVersion).join(Game).where(Game.root_id == root.id)
            )
        )
        .scalars()
        .all()
    )
    for version in known:
        existing[version.source_path or version.file_path] = version.game_id
    loose_paths = set(await session.scalars(select(Game.folder_path).where(
        Game.root_id == root.id, Game.is_deleted.is_(False), ~Game.versions.any())))
    catalog = Catalog(config, runtime.job.actor_id, runtime)
    inventory_complete = True
    try:
        try:
            files = preflight[0] if preflight is not None else await collect_inventory(runtime, root, source, ignored)
        except AgentStopped:
            raise
        except Exception:
            inventory_complete = False
            files = []
            await record(
                runtime, root.id, "", "fallback", "目录无法进行智能分析，使用常规扫描"
            )
        candidates = game_discovery_files(files)
        if len(candidates) != len(files):
            logger.info('Agent discovery skipped nested EXE backups: job=%s root=%s count=%d',
                        runtime.job.id, root.id, len(files) - len(candidates))
        for parent, siblings in discovery_batches(candidates):
            if not any(
                f["archive"] or f["relative"].lower().endswith(".exe") for f in siblings
            ):
                continue
            for start in range(0, len(siblings), 40):
                await runtime.check()
                batch = siblings[start : start + 40]
                snapshot = [
                    {k: f[k] for k in ("id", "relative", "size", "modified", "archive")}
                    for f in batch
                ]
                digest = discovery_digest(root, source_path, snapshot, runtime.settings, catalog.scrapers)
                old = (
                    await session.execute(
                        select(AgentResult)
                        .where(
                            AgentResult.fingerprint == digest,
                            AgentResult.status == "identified",
                        )
                        .order_by(AgentResult.id.desc())
                        .limit(1)
                    )
                ).scalar_one_or_none()
                if old is not None and not runtime.job.request.get("retry"):
                    batch_archives = [f for f in batch if f["archive"]]
                    executables = [f for f in batch if f['relative'].lower().endswith('.exe')]
                    if (batch_archives or executables) and all(f['path'] in existing for f in batch_archives) and all(
                        canonical_source_path(root.source_type, root.source_id, posixpath.dirname(f['path'])) in loose_paths
                        for f in executables
                    ):
                        assigned.update(f["path"] for f in batch_archives)
                        assigned.update(f['path'] for f in executables)
                        await record(
                            runtime,
                            parent or str(root.id),
                            digest,
                            "cached",
                            "复用未变化目录的现有归组",
                        )
                        continue
                tools = catalog.tools()
                tools["inspect_file"] = (
                    tool_spec(
                        "inspect_file",
                        "Read archive listing or bounded instructions from this inventory",
                        object_schema({"file": {"type": "integer"}}),
                    ),
                    lambda args, batch=batch: inspect_tool(
                        root, source, batch, runtime.settings, args
                    ),
                )
                previous = await session.scalar(select(AgentResult.data).where(
                    AgentResult.fingerprint == digest, AgentResult.data['item_kind'].as_string() == 'directory'
                ).order_by(AgentResult.id.desc()).limit(1))
                failures = dict((previous or {}).get('bad_requests', {}))
                runtime.model_attempts = ModelAttempts(runtime, failures, digest)
                try:
                    data = await runtime.reason(
                        "discovery",
                        {
                            "files": snapshot,
                            "sources": [s.source_name for s in catalog.scrapers],
                        },
                        Discovery.model_json_schema(),
                        tools,
                    )
                    proposals = Discovery.model_validate(data).groups
                    accepted = []
                    for proposal in proposals:
                        if proposal.candidate >= len(catalog.results):
                            continue
                        selected = [f for f in batch if f["id"] in proposal.files]
                        if len(selected) != len(set(proposal.files)) or any(
                            f["path"] in assigned for f in selected
                        ):
                            continue
                        owners = {
                            existing[f["path"]]
                            for f in selected
                            if f["path"] in existing
                        }
                        if len(owners) > 1:
                            await record(
                                runtime,
                                parent,
                                digest,
                                "review",
                                "文件已属于多个游戏，保留原归组",
                            )
                            continue
                        result = catalog.results[proposal.candidate]
                        identity = (result.source_name, result.source_id)
                        new_archives = [f for f in selected if f['archive'] and f['path'] not in existing]
                        if new_archives and (owners or known_identities.get(identity) or identity in identity_groups):
                            if not matches_source_titles(new_archives, result):
                                await record(runtime, parent, digest, 'review', '文件与目录名不能核实该作品版本，未自动并入已有游戏')
                                continue
                        if not owners and new_archives and known_identities.get(identity):
                            owners.add(known_identities[identity])
                        archives = [
                            ArchiveFile(Path(f["path"]).name, f["path"], f["size"], f['modified'])
                            for f in selected
                            if f["archive"]
                        ]
                        executables = [
                            f
                            for f in selected
                            if f["relative"].lower().endswith(".exe")
                        ]
                        if not archives and not executables:
                            continue
                        path = (
                            archives[0].filepath
                            if archives
                            else posixpath.dirname(executables[0]["path"])
                        )
                        if owners:
                            owner = await session.get(Game, next(iter(owners)))
                            if not all(_anchor_matches(result, {f: getattr(owner, f) for f in ID_FIELDS})):
                                assigned.update(f['path'] for f in selected if f['path'] in existing)
                                await record(runtime, parent, digest, 'review', '候选作品与文件已有的作品 ID 冲突，保留归属待核实')
                                continue
                            if (owner.metadata_locked or owner.name_locked or owner.nsfw_manual or owner.is_deleted or owner.entry_source != 'library'
                                    or (new_archives and owner.release_date and result.release_date and owner.release_date != result.release_date)):
                                assigned.update(f['path'] for f in selected if f['path'] in existing)
                                if new_archives:
                                    await record(runtime, parent, digest, 'review', '已有条目锁定或发行版本不符，新增文件交给常规扫描')
                                continue
                            path = owner.folder_path
                            prefix = f"openlist://{root.source_id or 0}"
                            if path.startswith(prefix + '/'):
                                path = path[len(prefix) :]
                        if not archives:
                            identity = ('directory', path)
                        if identity in identity_groups:
                            target = identity_groups[identity]
                            if owners and target.path != path:
                                await record(
                                    runtime,
                                    parent,
                                    digest,
                                    "review",
                                    "同一作品已有不同归组，保留管理员的现有记录",
                                )
                                continue
                            target.archives.extend(archives)
                        else:
                            target = GameFolder(result.title, path, archives, verified=True)
                            identity_groups[identity] = target
                            groups.append(
                                CompanyFolder(
                                    result.developer or "未知会社",
                                    source_path,
                                    [target],
                                )
                            )
                        assigned.update(f["path"] for f in selected)
                        accepted.append(
                            {
                                "name": result.title,
                                "source": result.source_name,
                                "source_id": result.source_id,
                                "evidence": proposal.evidence,
                                "directory_only": not archives,
                            }
                        )
                    remaining = sum(
                        (f["archive"] or f["relative"].lower().endswith(".exe"))
                        and f["path"] not in assigned
                        for f in batch
                    )
                    if accepted:
                        outcome = "partial" if remaining else "identified"
                        summary = f"已识别 {len(accepted)} 组游戏"
                        if remaining:
                            summary += f"；另有 {remaining} 个候选文件交给常规扫描"
                    else:
                        outcome = "unmatched" if remaining else "skipped"
                        summary = (
                            "未获得可验证的匹配，交给常规扫描"
                            if remaining
                            else "保留已有锁定或归组记录"
                        )
                    await record(
                        runtime,
                        parent or str(root.id),
                        digest,
                        outcome,
                        summary,
                        {"groups": accepted, "unresolved_files": remaining},
                    )
                except (ModelError, ValueError) as exc:
                    outcome, summary = fallback_details(exc)
                    await record(
                        runtime,
                        parent or str(root.id),
                        digest,
                        outcome,
                        summary,
                        {"bad_requests": failures},
                    )
                finally:
                    runtime.model_attempts = None
        await runtime.check()
        exclusions = (
            scanner_ignore_paths(root.source_type or "local", root.source_id, ignored)
            | assigned
        )
        structure, depth = (
            getattr(config, "_scan_structure", "company_game"),
            getattr(config, "_scan_depth", None),
        )
        if preflight is not None:
            regular = preflight[1]
            for company in regular.companies:
                for group in company.games:
                    group.archives = [
                        a for a in group.archives if a.filepath not in assigned
                    ]
        elif root.source_type == "openlist":
            regular = await asyncio.to_thread(
                scan_source,
                adapter_from_source(source, "openlist"),
                source_path,
                exclusions,
                structure,
                depth,
            )
        else:
            regular = await asyncio.to_thread(
                scan_root, source_path, exclusions, structure, depth
            )
        regular.companies = [
            CompanyFolder(c.name, c.path, [g for g in c.games if g.archives])
            for c in regular.companies
        ]
        accounted = assigned | {
            a.filepath for c in regular.companies for g in c.games for a in g.archives
        }
        unresolved = [
            f["relative"]
            for f in candidates
            if f["path"] not in accounted
            and (f["archive"] or f["relative"].lower().endswith(".exe"))
        ]
        if unresolved:
            await record(
                runtime,
                root.id,
                "",
                "review",
                f"{len(unresolved)} 个文件尚未识别，保留原文件待确认",
                {"files": unresolved[:200]},
            )
        regular.companies.extend(groups)
        await guard_empty_root(
            root.id,
            any(i["archive"] or i["path"].lower().endswith(".exe") for i in files)
            or any(c.games for c in regular.companies),
            session,
        )
        await import_from_root(
            root.id, config, session, scan_override=regular, preserve_unseen=True,
            inventory=files if inventory_complete else None,
        )
        return files
    finally:
        await catalog.close()
