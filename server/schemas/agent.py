from typing import Literal
from urllib.parse import urlsplit

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator


class AgentSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")
    enabled: bool = False
    provider: str = Field(default="openai", max_length=40)
    protocol: Literal["chat", "responses", "anthropic", "gemini", "ollama"] = "chat"
    base_url: str = Field(default="https://api.openai.com/v1", max_length=2048)
    model: str = Field(default="", max_length=200)
    api_key: str | None = Field(default=None, max_length=4096)
    proxy_mode: Literal["direct", "inherit", "custom"] = "direct"
    proxy_url: str = Field(default="", max_length=2048)
    proxy_username: str = Field(default="", max_length=256)
    proxy_password: str | None = Field(default=None, max_length=4096)
    vision: bool = False
    image_nsfw: bool = False
    image_nsfw_recheck: bool = False
    timeout: int = Field(default=90, ge=10, le=300)
    max_calls: int = Field(default=0, ge=0)
    max_tokens: int = Field(default=0, ge=0)
    rounds: int = Field(default=8, ge=2, le=20)
    cover_language: Literal["zh", "original", "source"] = "zh"
    background_preference: Literal["artwork", "screenshot"] = Field(
        default="artwork", description="管理员设置：智能体游戏刮削及其兜底优先选用的背景类型，首选不可用时尝试另一类。"
    )
    cover_fallback: Literal["original", "keep", "review"] = "original"
    portrait: bool = True
    high_resolution: bool = True
    name_language: Literal["zh", "original", "source"] = "zh"
    translate_description: bool = False
    preferences: str = Field(default="", max_length=3000)
    patch_preferences: str = Field(default="", max_length=3000)
    patch_steam_name: bool = True
    update_mode: Literal["missing", "overwrite"] = "missing"
    game_ask: bool = True
    patch_ask: bool = True
    game_default: Literal["regular", "agent"] = "regular"
    patch_default: Literal["regular", "agent"] = "regular"
    scheduled_game: Literal["regular", "agent"] = "regular"
    scheduled_patch: Literal["regular", "agent"] = "regular"
    remote_archive_mb: int = Field(default=64, ge=0, le=512)

    @model_validator(mode="after")
    def validate_image_nsfw(self):
        if self.image_nsfw and not self.vision:
            raise ValueError(
                "自动识别图片 NSFW 需要先开启图片分析，并使用支持图片输入的模型"
            )
        return self

    @field_validator("base_url", "proxy_url")
    @classmethod
    def validate_url(cls, value, info):
        if not value and info.field_name == "proxy_url":
            return ""
        url = urlsplit(value)
        schemes = (
            {"http", "https"}
            if info.field_name == "base_url"
            else {"http", "https", "socks5", "socks5h"}
        )
        if (
            url.scheme not in schemes
            or not url.hostname
            or url.username
            or url.password
            or url.query
            or url.fragment
        ):
            raise ValueError(
                "地址必须是无凭据和查询参数的 HTTP/HTTPS 地址（代理可使用 SOCKS5）"
            )
        return value.rstrip("/")


class AgentRequest(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["game", "patch", "scrape"]
    root_ids: list[int] = Field(default_factory=list, max_length=1000)
    game_ids: list[int] = Field(default_factory=list, max_length=10000)
    patch_keys: list[str] = Field(default_factory=list, max_length=10000)
    retry: bool = False
    clear_existing: bool = False
    artwork: Literal['cover', 'background'] | None = None

    @model_validator(mode="after")
    def validate_clear_scope(self):
        if self.artwork and (self.kind != 'game' or not self.game_ids or self.clear_existing or self.patch_keys):
            raise ValueError('仅补图需要明确指定游戏条目')
        if self.clear_existing and (
            self.kind != "game" or self.game_ids or self.patch_keys
        ):
            raise ValueError("清空重扫仅支持游戏库范围")
        return self


class IgnoreResults(BaseModel):
    ids: list[int] = Field(min_length=1, max_length=1000)
