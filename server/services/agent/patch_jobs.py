from __future__ import annotations

import asyncio
from datetime import datetime
from pathlib import Path

from config import load_config
from models.file_source import FileSource
from pydantic import BaseModel, Field
from services.agent.inventory import (
    inspect_file,
    relative_path,
)
from services.agent.job_records import (
    cached,
    collect_inventory,
    fallback_details,
    fingerprint,
    record,
    start_item,
)
from services.agent.metadata import (
    Catalog,
)
from services.agent.providers import tool_spec
from services.agent.runtime import (
    AgentStopped,
    object_schema,
)
from services.file_source import (
    SourceUnavailable,
    adapter_from_source,
    canonical_source_path,
)


class PatchSelection(BaseModel):
    candidate: int = Field(ge=0)
    patch_dir: str = Field(default="", max_length=512)
    target_dir: str = Field(default="", max_length=512)
    copy_only: bool = False
    instruction_quote: str = Field(default="", max_length=1000)
    evidence: str = Field(min_length=1, max_length=2000)


async def patch_scan(runtime):
    from services import patch_records
    from services.patch_discovery import (
        DEFAULT_TYPE_KEYWORDS,
        enrich_identity,
        guess_app_id,
        guess_type,
    )

    session, config = runtime.session, load_config()
    index = patch_records.get_patch_index_dir(config)
    index.mkdir(parents=True, exist_ok=True)
    roots = await patch_records.patch_roots(session)
    current = patch_records.load_all_patches(index)
    by_id = {patch_records.make_patch_id(p): p for p in current}
    inventories = []
    for root in roots:
        await start_item(runtime, "directory", root.id, root.path)
        source = (
            await session.get(FileSource, root.source_id) if root.source_id else None
        )
        fallback = None
        try:
            files = await collect_inventory(runtime, root, source, set())
        except AgentStopped:
            raise
        except Exception:
            from services.patch_discovery import scan_patches_dir, scan_patches_source

            try:
                if root.source_type == "openlist":
                    fallback = await asyncio.to_thread(
                        scan_patches_source,
                        adapter_from_source(source, "openlist"),
                        root.path,
                        "openlist",
                        root.source_id,
                        root.analysis_mode,
                    )
                else:
                    fallback = await asyncio.to_thread(
                        scan_patches_dir, Path(root.path), root.analysis_mode
                    )
                    for entry in fallback:
                        entry["source_path"] = str(Path(root.path) / entry["file"])
                        entry["file"] = entry["source_path"]
                        entry["source_type"] = "local"
                        entry["source_id"] = None
                files = []
            except AgentStopped:
                raise
            except Exception as exc:
                raise SourceUnavailable("补丁目录无法完整读取，原索引已保留") from exc
        if (
            not fallback
            and not any(i["archive"] for i in files)
            and any(
                patch_records.patch_in_root(p, root, patch_records.get_patches_dir(config))
                for p in current
            )
        ):
            raise SourceUnavailable(f"补丁目录 #{root.id} 意外为空，原索引已保留")
        inventories.append((root, source, files, fallback))
    selected_keys = set(runtime.job.request.get("patch_keys") or [])
    plan = {}
    for root, _, files, fallback in inventories:
        for entry in fallback or []:
            entry.pop("patch_id", None)
            key = patch_records.make_patch_id(entry)
            if not selected_keys or key in selected_keys:
                plan[key] = Path(entry.get("display_file") or entry["file"]).name
        for item in files:
            if item["archive"]:
                key = patch_records.make_patch_id({"source_type": root.source_type, "source_id": root.source_id, "source_path": item["path"]})
                if not selected_keys or key in selected_keys:
                    plan[key] = Path(item["relative"]).name
    runtime.job.item_plan = plan
    runtime.job.current_item = None
    await session.commit()
    session.expire(runtime.job, ["item_plan"])
    for root, source, files, fallback in inventories:
        await runtime.check()
        if fallback is not None:
            await start_item(runtime, "directory", root.id, root.path)
            from services.patch_index import load_existing, publish_scan_index
            path = index / "patches.json"
            snapshot = load_existing(path)
            latest = {patch_records.make_patch_id(p): p for p in (snapshot or {}).get("patches", [])}
            fallback_keys = []
            for entry in fallback:
                key = patch_records.make_patch_id(entry)
                if selected_keys and key not in selected_keys:
                    continue
                old = latest.get(key, {})
                fallback_keys.append(key)
                if not old.get("locked") and not old.get("metadata_locked"):
                    latest[key] = {
                        **entry,
                        **{k: v for k, v in old.items() if v not in (None, "")},
                        "size": entry.get("size", 0),
                    }
            if fallback_keys:
                publish_scan_index(path, {"patches": list(latest.values())}, expected=snapshot)
            await record(runtime, root.id, '', 'fallback', '智能清单不可用，该目录已使用常规补丁扫描', {"fallback_completed": True})
            for key in fallback_keys:
                await runtime.check()
                await start_item(runtime, "patch", key, plan[key])
                result = latest[key]
                if result.get("locked") or result.get("metadata_locked"):
                    await record(runtime, key, "", "skipped", "补丁已锁定，保留原配置")
                else:
                    confirmed = result.get("manifest_status") == "confirmed"
                    await record(runtime, key, "", "applied" if confirmed else "review",
                                 "常规扫描已完成" if confirmed else "补丁已识别，安装配置待确认", {"patch": result})
            continue
        for item in files:
            if not item["archive"]:
                continue
            await runtime.check()
            record_data = {
                "file": canonical_source_path(
                    root.source_type, root.source_id, item["path"]
                ),
                "source_path": item["path"],
                "source_type": root.source_type,
                "source_id": root.source_id,
                "display_file": item["relative"],
                "size": item["size"],
                "analysis_mode": root.analysis_mode or "auto",
            }
            key = patch_records.make_patch_id(record_data)
            if selected_keys and key not in selected_keys:
                continue
            previous = dict(by_id.get(key) or {})
            await start_item(runtime, "patch", key, plan[key])
            if previous.get("locked") or previous.get("metadata_locked"):
                await record(runtime, key, "", "skipped", "补丁已锁定，保留原配置")
                continue
            digest = fingerprint(
                [
                    root.id,
                    item["relative"],
                    item["size"],
                    item["modified"],
                    previous.get("manifest_updated_at"),
                ],
                runtime.settings,
            )
            if await cached(runtime, digest):
                await record(runtime, key, digest, "cached", "复用未变化补丁的配置")
                continue
            catalog = Catalog(config, runtime.job.actor_id, runtime)
            outcome, summary = "fallback", "智能分析未完成，使用原有补丁识别"
            try:
                documents = {}

                async def inspect(
                    args, root=root, source=source, item=item, documents=documents
                ):
                    data = await inspect_file(root, source, item, runtime.settings)
                    documents.update(data)
                    return data

                tools = catalog.tools()
                tools["inspect_patch"] = (
                    tool_spec(
                        "inspect_patch",
                        "Read the patch archive listing and installation documents",
                        object_schema({}),
                    ),
                    inspect,
                )
                data = await runtime.reason(
                    "patch",
                    {
                        "file": item["relative"],
                        "preferences": runtime.settings.patch_preferences,
                        "sources": [s.source_name for s in catalog.scrapers],
                    },
                    PatchSelection.model_json_schema(),
                    tools,
                )
                proposal = PatchSelection.model_validate(data)
                if proposal.candidate >= len(catalog.results):
                    raise ValueError()
                result = catalog.results[proposal.candidate]
                app_id = (
                    result.source_id
                    if result.source_name == "steam"
                    else result.external_ids.get("steam")
                )
                if not app_id or not str(app_id).isdigit():
                    raise ValueError("缺少经过验证的 Steam ID")
                if previous.get("manifest_status") == "confirmed" and str(
                    previous.get("app_id") or ""
                ) != str(app_id):
                    await record(
                        runtime,
                        key,
                        digest,
                        "review",
                        "新匹配与已配置的游戏不一致，保留原配置",
                    )
                    continue
                name = result.title
                if runtime.settings.patch_steam_name:
                    from services.patch_discovery import steam_name_for_app_id

                    steam_name = await asyncio.to_thread(steam_name_for_app_id, app_id)
                    name = steam_name or name
                record_data.update(
                    app_id=str(app_id),
                    game_name=name,
                    type=guess_type(item["relative"], DEFAULT_TYPE_KEYWORDS),
                )
                summary = proposal.evidence
                src = relative_path(proposal.patch_dir, allow_empty=True)
                dest = relative_path(proposal.target_dir, allow_empty=True)
                text = "\n".join(d["text"] for d in documents.get("documents", []))
                entries = documents.get("tree", [])
                quoted = proposal.instruction_quote.strip()
                has_source = any(
                    e.get("type") == "file"
                    and (not src or e["path"].startswith(src + "/"))
                    for e in entries
                )
                if (
                    proposal.copy_only
                    and documents.get("complete")
                    and len(quoted) >= 12
                    and quoted in text
                    and has_source
                ):
                    if previous.get("manifest_status") != "confirmed":
                        record_data.update(
                            patch_dir=src,
                            target_dir=dest,
                            manifest_status="confirmed",
                            manifest_updated_at=datetime.utcnow().isoformat(),
                        )
                    outcome = "applied"
                else:
                    outcome = "review"
                    summary += "；复制目录依据不足，保持待配置"
            except AgentStopped:
                raise
            except Exception as exc:
                outcome, summary = fallback_details(exc)
                app_id = await asyncio.to_thread(
                    guess_app_id, item["relative"], Path(item["path"]).name
                )
                app_id, name = await asyncio.to_thread(
                    enrich_identity, app_id, Path(item["path"]).name
                )
                if app_id and runtime.settings.patch_steam_name:
                    from services.patch_discovery import steam_name_for_app_id

                    try:
                        name = (
                            await asyncio.to_thread(steam_name_for_app_id, app_id)
                            or name
                        )
                    except Exception:
                        pass
                record_data.update(
                    app_id=app_id,
                    game_name=name,
                    type=guess_type(item["relative"], DEFAULT_TYPE_KEYWORDS),
                )
            finally:
                await catalog.close()
            await runtime.check()
            # Re-read before applying so a manual configuration made during analysis wins.
            from services.patch_index import load_existing, publish_scan_index
            target = index / "patches.json"
            snapshot = load_existing(target)
            latest = {patch_records.make_patch_id(p): patch_records.normalize_patch_record(p) for p in (snapshot or {}).get("patches", [])}
            if latest.get(key, {}) != previous:
                await record(
                    runtime, key, digest, "review", "分析期间补丁配置已变化，保留原配置"
                )
                continue
            merged = {**previous, **record_data}
            if previous.get("name_locked"):
                merged["game_name"] = previous.get("game_name", "")
            merged.setdefault("patch_dir", "")
            merged.setdefault("target_dir", "")
            merged.setdefault("manifest_status", "pending")
            latest[key] = merged
            try:
                publish_scan_index(target, {"patches": list(latest.values())}, expected=snapshot)
            except SourceUnavailable:
                await record(runtime, key, digest, "review", "补丁索引已变化或正在写入，未覆盖现有记录")
                continue
            by_id[key] = merged
            digest = fingerprint(
                [
                    root.id,
                    item["relative"],
                    item["size"],
                    item["modified"],
                    merged.get("manifest_updated_at"),
                ],
                runtime.settings,
            )
            await record(runtime, key, digest, outcome, summary, {"patch": merged,
                         "fallback_completed": outcome.endswith("fallback") and merged.get("manifest_status") == "confirmed"})
