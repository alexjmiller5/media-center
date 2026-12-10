import json
from hashlib import sha256
from pathlib import Path
from uuid import UUID

import httpx

from core.capture_runtime import capture_service
from core.capture_service import gateway_http_response
from core.hub import HubClient

PROFILE = {"id": "fixture-capture", "revision": "a" * 64}
POLICY = {"id": "fixture-podcast", "revision": "b" * 64}
SCOPES = ["rows:create:fixture-podcast:" + "b" * 64, "tables:read:podcast_episodes:id"]
CANONICAL = "https://open.spotify.com/episode/fixture"
REQUEST_ID = str(UUID(int=42))
GATEWAYS = {
    "fixture": {
        "hash": sha256(b"fixture-gateway").hexdigest(),
        "namespace": "fixture-original",
        "categories": ["podcasts", "movies"],
        "fields": ["saved"],
    },
}


def _exercise(*, extra_scope=False, category="podcasts", interrupted=False):
    actions = []
    stored_rows = {}
    request = {
        "request_id": REQUEST_ID,
        "input": {"url": CANONICAL + "?si=tracking"},
        "intent": "save",
    }
    envelope = {
        "action": "submit",
        "subject": "c" * 64,
        "allowed_fields": ["saved"],
        "request": request,
    }

    def transport(req):
        assert req.url.host == "hub.fixture.invalid"
        assert req.headers["authorization"] == "Bearer scoped-fixture"
        actions.append(req.url.path)
        if req.url.path == "/v1/session":
            return httpx.Response(
                200,
                json={
                    "scopes": SCOPES + (["tables:write:podcast_episodes"] if extra_scope else []),
                    "enrollmentProfile": PROFILE,
                    "capabilities": {
                        "schema": "none",
                        "replica_sync": False,
                        "rowCreation": {"protocol": "atomic-origin-v1", "policies": [POLICY]},
                    },
                },
            )
        body = json.loads(req.content)
        if req.url.path == "/v1/rows/pull":
            rows = list(stored_rows.values())
            return httpx.Response(200, json={"rows": rows})
        assert req.url.path == "/v1/rows/create"
        assert body["policy"] == POLICY
        assert body["sourceId"] == body["target"]["id"] == CANONICAL
        assert body["values"] == {
            "title": "Fixture Episode",
            "url": CANONICAL,
            "status": "Not Started",
            "saved": 1,
        }
        stored_rows[CANONICAL] = {
            "id": CANONICAL,
            **body["values"],
            "deleted_at": None,
            "updated_at": "first",
            "hub_at": "first",
        }
        return httpx.Response(200, json={"id": CANONICAL, "policy": POLICY, "kind": "created"})

    def model(source, instructions, schema):
        actions.append("model")
        assert source == request["input"]
        assert "podcast" in instructions.lower()
        assert schema["type"] == "object"
        return {
            "category": category,
            "url": "https://open.spotify.com/episode/substituted",
            "fields": {},
            "metadata": {"title": "Fixture Episode"},
        }

    with httpx.Client(transport=httpx.MockTransport(transport)) as http:
        hub = HubClient("https://hub.fixture.invalid", "scoped-fixture", http)
        store = {}
        service = capture_service(
            store, GATEWAYS, hub, model, profile=PROFILE, scopes=SCOPES, policy=POLICY
        )
        auth = "Bearer fixture-gateway"
        raw = json.dumps(envelope).encode()
        assert gateway_http_response(service, "Bearer wrong", raw)[0] == 401
        assert not actions
        assert gateway_http_response(service, auth, raw) == (
            200,
            {"request_id": REQUEST_ID, "state": "received"},
        )
        caller = service.authenticate(auth, envelope)
        if interrupted:
            job = next(iter(store.values()))
            job.update(
                state="processing",
                phase="writing",
                resolution={
                    "table": "podcast_episodes",
                    "identity": CANONICAL,
                    "kind": "podcastEpisode",
                    "values": {"saved": 1},
                },
            )
        receipt = service.process(caller, REQUEST_ID)
        if receipt["state"] == "saved":
            prior = actions.copy()
            assert gateway_http_response(service, auth, raw) == (200, receipt)
            assert service.process(caller, REQUEST_ID) == receipt
            assert actions == prior
        return receipt, actions


def test_owned_workflow_preserves_identity_and_creates_once():
    receipt, actions = _exercise()
    assert receipt == {
        "request_id": REQUEST_ID,
        "state": "saved",
        "item": {"kind": "podcastEpisode", "id": CANONICAL},
    }
    assert actions == [
        "/v1/session",
        "model",
        "/v1/rows/pull",
        "/v1/rows/pull",
        "/v1/rows/create",
        "/v1/rows/pull",
    ]


def test_wrong_authority_holds_before_inference_or_writes():
    receipt, actions = _exercise(extra_scope=True)
    assert receipt["state"] == "uncertain"
    assert actions == ["/v1/session"]


def test_movie_confirmation_holds_before_soma_row_access():
    receipt, actions = _exercise(category="movies")
    assert receipt["state"] == "needs_review"
    assert actions == ["/v1/session", "model"]


def test_interrupted_write_requires_the_same_scoped_authority():
    receipt, actions = _exercise(extra_scope=True, interrupted=True)
    assert receipt["state"] == "uncertain"
    assert actions == ["/v1/session"]


def test_endpoint_passes_only_bound_caller_and_launches_serialized_processing():
    from core.capture_runtime import gateway_response

    events = []

    def invoke(action, operation):
        events.append((action, operation))
        assert "authorization" not in operation
        assert operation["caller"] == {
            "gateway": "fixture",
            "subject": "c" * 64,
            "allowed_fields": ["saved"],
        }
        return {"request_id": REQUEST_ID, "state": "received" if action == "submit" else "saved"}

    def enqueue(operation):
        events.append(("process", operation))

    payload = {
        "action": "submit",
        "subject": "c" * 64,
        "allowed_fields": ["saved"],
        "request": {"request_id": REQUEST_ID, "input": {"url": CANONICAL}, "intent": "save"},
    }
    assert gateway_response(GATEWAYS, "Bearer wrong", payload, invoke, enqueue)[0] == 401
    assert not events
    assert gateway_response(GATEWAYS, "Bearer fixture-gateway", payload, invoke, enqueue) == (
        200,
        {"request_id": REQUEST_ID, "state": "received"},
    )
    assert [action for action, _ in events] == ["submit", "process"]
    assert events[1][1] == {"caller": events[0][1]["caller"], "request_id": REQUEST_ID}
    get_payload = {
        "action": "get",
        "subject": payload["subject"],
        "allowed_fields": ["saved"],
        "request_id": REQUEST_ID,
    }
    assert (
        gateway_response(GATEWAYS, "Bearer fixture-gateway", get_payload, invoke, enqueue)[0] == 200
    )
    assert [action for action, _ in events] == ["submit", "process", "get"]


def test_endpoint_checks_shape_before_calling_owner_and_preserves_conflict_status():
    from core.capture_runtime import gateway_response
    from core.capture_service import Conflict

    def fail_if_called(*args):
        raise AssertionError("Invalid request reached the owner worker")

    body = {
        "action": "submit",
        "subject": "c" * 64,
        "allowed_fields": ["saved"],
        "request": {"request_id": REQUEST_ID, "input": {"url": CANONICAL}, "intent": "save"},
    }
    assert (
        gateway_response(
            GATEWAYS,
            "Bearer fixture-gateway",
            {**body, "gateway": "forged"},
            fail_if_called,
            fail_if_called,
        )[0]
        == 400
    )

    def conflict(*args):
        raise Conflict("request UUID already used")

    assert (
        gateway_response(GATEWAYS, "Bearer fixture-gateway", body, conflict, fail_if_called)[0]
        == 409
    )


def test_modal_endpoint_without_capture_configuration_has_no_side_effects(monkeypatch):
    monkeypatch.syspath_prepend(str(Path(__file__).resolve().parents[1]))
    from app import media_capture_endpoint

    monkeypatch.delenv("CAPTURE_GATEWAYS", raising=False)
    response = media_capture_endpoint.local({}, authorization="Bearer fixture-gateway")
    assert response.status_code == 503
    assert json.loads(response.body) == {"error": "capture unavailable"}


def test_modal_secret_projections_keep_poller_authority_out_of_capture(monkeypatch):
    monkeypatch.syspath_prepend(str(Path(__file__).resolve().parents[1]))
    from scripts.sync_secrets import split_secrets

    config = {
        "SOMA_HUB_URL": "https://hub.fixture.invalid",
        "SOMA_HUB_TOKEN": "poller-fixture",
        "CAPTURE_SOMA_HUB_TOKEN": "capture-fixture",
        "CAPTURE_SOMA_AUTHORITY": "authority-fixture",
        "CAPTURE_GATEWAYS": "gateways-fixture",
        "CAPTURE_WORKERS_AI_ACCOUNT_ID": "account-fixture",
        "CAPTURE_WORKERS_AI_TOKEN": "model-fixture",
        "CAPTURE_WORKERS_AI_MODEL": "model-name-fixture",
    }
    poller, capture, gateway = split_secrets(config)
    assert set(poller) == {"SOMA_HUB_URL", "SOMA_HUB_TOKEN"}
    assert set(capture) == set(config) - {"SOMA_HUB_TOKEN"}
    assert capture["CAPTURE_SOMA_HUB_TOKEN"] == "capture-fixture"
    assert gateway == {"CAPTURE_GATEWAYS": "gateways-fixture"}
