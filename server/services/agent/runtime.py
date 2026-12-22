from __future__ import annotations

import asyncio
import json
import logging
import time
from collections import Counter
from pathlib import Path

from sqlalchemy import update

from models.agent import AgentConfig
from models.user import User
from services.agent.providers import ModelClient, ModelError, ModelHTTPError, ModelTransportError, tool_spec
from services.agent.settings import load_runtime_settings
from services.task_stop import checkpoint, stoppable_request

logger = logging.getLogger(__name__)

async def set_model_pause(session, revision, pause=None):
    await session.execute(update(AgentConfig).where(
        AgentConfig.id == 1, AgentConfig.revision == revision,
    ).values(model_pause=pause))
    await session.commit()


class AgentStopped(Exception):
    pass


class AgentBudget(ModelError):
    pass


class AgentConfigurationChanged(AgentBudget):
    pass


class Runtime:
    def __init__(self, session, job, settings, revision):
        self.session, self.job, self.settings, self.revision = (
            session,
            job,
            settings,
            revision,
        )
        self.client = ModelClient(settings)
        self.game_scan = None
        self.model_attempts = None
        self.scan_counts = Counter()
        self.model_pause = ''

    async def pause_model(self, reason, seconds=None):
        self.model_pause = reason
        await set_model_pause(self.session, self.revision, {
            'reason': reason, 'job_id': self.job.id,
            'until': time.time() + seconds if seconds is not None else None,
        })
        logger.warning('Agent model paused: job=%s reason=%s seconds=%s', self.job.id, reason, seconds)

    async def check(self, *, model=False):
        checkpoint()
        await self.session.refresh(self.job)
        if self.job.cancel_requested:
            raise AgentStopped()
        if self.job.actor_id is not None:
            actor = await self.session.get(
                User, self.job.actor_id, populate_existing=True
            )
            if actor is None or actor.role != "admin" or actor.status != "active":
                raise AgentStopped()
        settings, revision, pause = await load_runtime_settings(self.session)
        if not settings.enabled:
            raise AgentStopped()
        if model and revision != self.revision:
            excluded = {
                "game_ask",
                "patch_ask",
                "game_default",
                "patch_default",
                "scheduled_game",
                "scheduled_patch",
            }
            if settings.model_dump(exclude=excluded) != self.settings.model_dump(
                exclude=excluded
            ):
                raise AgentConfigurationChanged("模型配置已变化，剩余项目使用常规处理")
        if model:
            self.model_pause = ''
            if pause and (pause['job_id'] == self.job.id or pause['until'] is None or pause['until'] > time.time()):
                self.model_pause = pause['reason']
                raise ModelError(self.model_pause)
        if (
            model
            and self.settings.max_calls > 0
            and self.job.calls >= self.settings.max_calls
        ):
            raise AgentBudget(
                f"请求次数达到限制（{self.job.calls}/{self.settings.max_calls}）"
            )
        if (
            model
            and self.settings.max_tokens > 0
            and self.job.tokens >= self.settings.max_tokens
        ):
            raise AgentBudget(
                f"Token 用量达到限制（{self.job.tokens}/{self.settings.max_tokens}）"
            )

    async def reason(
        self,
        skill: str,
        context: dict,
        schema: dict,
        tools: dict | None = None,
        images=None,
    ):
        attempts = self.model_attempts
        key = attempts.before(skill, context, images) if attempts else None
        try:
            answer = await self._reason(skill, context, schema, tools, images)
        except ModelError as exc:
            if attempts:
                attempts.finish(key, skill, exc)
            raise
        if attempts:
            attempts.finish(key, skill)
        return answer

    async def _reason(self, skill, context, schema, tools, images):
        prompt = (Path(__file__).parent / "skills" / f"{skill}.md").read_text()
        messages = [
            {
                "role": "system",
                "content": prompt
                + " Use the submit tool for the final structured result. No filesystem or network access except supplied tools.",
            },
            {
                "role": "user",
                "content": json.dumps(context, ensure_ascii=False),
                "images": images or [],
            },
        ]
        tools = tools or {}
        specs = [entry[0] for entry in tools.values()] + [
            tool_spec("submit", "Submit verified result or unresolved items", schema)
        ]
        for round_index in range(self.settings.rounds):
            stage = {
                "discovery": "游戏识别",
                "metadata": "作品资料" if self.game_scan else "资料与分类",
                "platform": "版本平台判定",
                "patch": "补丁配置",
                "image_nsfw": "封面与背景 NSFW 检测",
                "cover_quality": "单张正封面校验",
            }.get(skill, "分析")
            for attempt in range(3):
                await self.check(model=True)
                self.job.calls += 1
                if self.job.current_item:
                    self.job.current_item = {**self.job.current_item, "stage": stage}
                self.job.message = f"正在调用模型：{stage}（第 {self.job.calls} 次请求）"
                await self.session.commit()
                try:
                    result, tokens = await stoppable_request(self.client.turn(messages, specs))
                    break
                except (ModelHTTPError, ModelTransportError, asyncio.TimeoutError) as exc:
                    status = getattr(exc, 'status', None)
                    logger.warning('Agent model request failed: job=%s stage=%s round=%d attempt=%d error=%s',
                                   self.job.id, skill, round_index + 1, attempt + 1,
                                   exc if isinstance(exc, ModelError) else 'timeout')
                    if getattr(exc, 'configuration_error', False):
                        await self.pause_model(f'模型配置或访问权限异常，已暂停请求，请检查模型与凭据（HTTP {status}）')
                        raise
                    if status not in (None, 429, 502, 503, 504):
                        raise
                    delay = getattr(exc, 'retry_after', None) or (60 if status == 429 else 2 ** attempt)
                    if attempt == 2 or delay > 5:
                        await self.pause_model('模型限流或连接连续失败，本轮暂停请求', getattr(exc, 'retry_after', None) or 0)
                        raise ModelError(self.model_pause) from None
                    await stoppable_request(asyncio.sleep(delay))
            self.job.tokens += max(
                tokens,
                (len(messages[-1].get("content", "")) + len(result.get("content", "")))
                // 4,
            )
            await self.session.commit()
            await self.check()
            messages.append(result)
            calls = result.get("calls", [])
            if not calls:
                messages.append(
                    {
                        "role": "user",
                        "content": "Use a supplied tool. Finish using submit.",
                    }
                )
                continue
            inspected_images = []
            for index, call in enumerate(calls):
                if call["name"] == "submit":
                    return call["arguments"]
                await self.check()
                if index >= 8:
                    output = {"error": "Too many tool calls in one turn"}
                elif call["name"] not in tools:
                    output = {"error": "Unknown tool"}
                else:
                    try:
                        output = await asyncio.wait_for(
                            tools[call["name"]][1](call["arguments"]), timeout=120
                        )
                    except (AgentStopped, AgentBudget):
                        raise
                    except Exception:
                        output = {
                            "error": "Tool could not verify requested data; use another candidate or mark unresolved"
                        }
                images = output.pop("_images", []) if isinstance(output, dict) else []
                content = json.dumps(output, ensure_ascii=False)
                if len(content) > 48000:
                    content = json.dumps(
                        {"truncated": True, "preview": content[:46000]},
                        ensure_ascii=False,
                    )
                messages.append(
                    {
                        "role": "tool",
                        "tool_call_id": call["id"],
                        "name": call["name"],
                        "content": content,
                    }
                )
                if images:
                    inspected_images.extend(images)
            # Chat providers require every tool reply before another user message.
            if inspected_images:
                messages.append({"role": "user", "content": "Inspected candidate images, in tool call order.",
                                 "images": inspected_images})
        raise ModelError("智能分析达到调用轮数上限")


def object_schema(properties: dict, required=None):
    return {
        "type": "object",
        "properties": properties,
        "required": list(properties) if required is None else required,
        "additionalProperties": False,
    }
