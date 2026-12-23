from __future__ import annotations

import httpx


HIKARINAGI_BASE = "https://api.hikarinagi.org/v4"


def response_data(response: httpx.Response) -> dict:
    payload = response.json()
    if not isinstance(payload, dict) or payload.get("success") is not True:
        raise ValueError("Hikarinagi API 请求未成功")
    data = payload.get("data")
    if not isinstance(data, dict):
        raise ValueError("Hikarinagi API 响应格式错误")
    return data
