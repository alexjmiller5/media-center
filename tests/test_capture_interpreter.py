import json

import httpx
import pytest

from core.capture_interpreter import WorkersAI


def test_interpreter_transport_bounds_one_structured_request():
    def handle(request):
        assert request.url.path == "/client/v4/accounts/" + "a" * 32 + "/ai/run/@cf/google/fixture"
        assert request.headers["authorization"] == "Bearer fixture-token"
        body = json.loads(request.content)
        assert body["max_completion_tokens"] == 2048
        assert body["chat_template_kwargs"] == {"enable_thinking": False}
        assert body["response_format"]["json_schema"]["schema"] == {"type": "object"}
        assert json.loads(body["messages"][1]["content"]) == {"text": "fixture"}
        return httpx.Response(
            200,
            json={
                "success": True,
                "result": {
                    "choices": [
                        {
                            "finish_reason": "stop",
                            "message": {"content": '{"category":"podcasts"}'},
                        },
                    ]
                },
            },
        )

    with httpx.Client(transport=httpx.MockTransport(handle)) as http:
        run = WorkersAI(http, "a" * 32, "fixture-token", "@cf/google/fixture")
        assert run({"text": "fixture"}, "fixture instruction", {"type": "object"}) == {
            "category": "podcasts"
        }


@pytest.mark.parametrize("finish,content", [("length", "{}"), ("stop", "[]"), ("stop", "not JSON")])
def test_interpreter_rejects_incomplete_or_malformed_reply(finish, content):
    payload = {
        "success": True,
        "result": {
            "choices": [
                {"finish_reason": finish, "message": {"content": content}},
            ]
        },
    }
    with httpx.Client(
        transport=httpx.MockTransport(lambda r: httpx.Response(200, json=payload))
    ) as http:
        run = WorkersAI(http, "a" * 32, "fixture-token", "@cf/google/fixture")
        with pytest.raises(ValueError):
            run({"url": "https://fixture.invalid"}, "fixture instruction", {"type": "object"})
