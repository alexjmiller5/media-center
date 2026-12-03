"""Scoped, bounded Workers AI transport for the capture interpreter."""

import json
import re


class WorkersAI:
    def __init__(self, http, account, token, model):
        if (
            not re.fullmatch(r"[a-f0-9]{32}", account)
            or not token
            or not re.fullmatch(r"@cf/[a-z0-9_-]+/[a-z0-9_.-]+", model)
        ):
            raise ValueError("Invalid capture interpreter configuration")
        self.http = http
        self.url = f"https://api.cloudflare.com/client/v4/accounts/{account}/ai/run/{model}"
        self.token = token

    def __call__(self, source, instruction, schema):
        body = {
            "messages": [
                {"role": "system", "content": instruction},
                {"role": "user", "content": json.dumps(source, ensure_ascii=False)},
            ],
            "temperature": 0,
            "max_completion_tokens": 2048,
            "chat_template_kwargs": {"enable_thinking": False},
            "response_format": {
                "type": "json_schema",
                "json_schema": {"name": "media_capture", "schema": schema},
            },
        }
        raw = bytearray()
        with self.http.stream(
            "POST",
            self.url,
            headers={"Authorization": f"Bearer {self.token}"},
            json=body,
            timeout=60,
            follow_redirects=False,
        ) as response:
            if response.status_code != 200:
                raise RuntimeError(f"Capture inference HTTP {response.status_code}")
            for chunk in response.iter_bytes(chunk_size=8192):
                raw.extend(chunk)
                if len(raw) > 65536:
                    raise ValueError("Capture inference response too large")
        try:
            result = json.loads(raw)
            choices = result["result"]["choices"]
            if result["success"] is not True or len(choices) != 1:
                raise ValueError("Invalid capture inference response")
            choice = choices[0]
            if choice["finish_reason"] != "stop":
                raise ValueError("Incomplete capture inference response")
            answer = json.loads(choice["message"]["content"])
        except (TypeError, KeyError, IndexError, ValueError):
            raise ValueError("Invalid or incomplete capture inference response") from None
        if not isinstance(answer, dict):
            raise ValueError("Capture inference must return an object")
        return answer
