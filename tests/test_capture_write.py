"""End-to-end checked media edits through the real supported hub transport."""

import json

import httpx

from core.capture_write import save_media
from core.hub import HubClient


def fixture(row=None, *, patch_status=200):
    rows = {} if row is None else {"film": row}
    calls = []

    def handle(request):
        body = json.loads(request.content)
        calls.append((request.url.path, body))
        path = request.url.path
        if path == "/v1/rows/pull":
            return httpx.Response(
                200,
                json={
                    "rows": [
                        {col: row.get(col) for col in body["columns"]} for row in rows.values()
                    ]
                },
            )
        if path == "/v1/rows/create":
            identity = body["target"]["id"]
            rows[identity] = {
                **body["values"],
                "id": identity,
                "deleted_at": None,
                "updated_at": body["updatedAt"],
                "hub_at": "hub-revision",
            }
            return httpx.Response(
                200, json={"kind": "created", "id": identity, "policy": body["policy"]}
            )
        if path == "/v1/rows/insert":
            item = body["rows"][0]
            rows[item["id"]] = {**item, "deleted_at": None, "hub_at": "hub-revision"}
            return httpx.Response(
                200, json={"inserted": [item["id"]], "existing": [], "rejected": []}
            )
        if path == "/v1/rows/patch":
            if patch_status != 200:
                return httpx.Response(patch_status, json={"error": "conflict"})
            assert body["expected_revision"] == {
                "updated_at": rows["film"]["updated_at"],
                "hub_at": "hub-revision",
            }
            rows["film"].update(body["values"])
            return httpx.Response(
                200, json={"id": "film", "revision": {"updated_at": "next", "hub_at": "next"}}
            )
        raise AssertionError("unexpected route " + path)

    return (
        HubClient(
            "https://hub.test.invalid",
            "own-capture-token",
            httpx.Client(transport=httpx.MockTransport(handle)),
        ),
        rows,
        calls,
    )


def test_new_save_inserts_once_existing_status_and_unknown_consumption_date_survive():
    hub, rows, calls = fixture()
    binding = {"table": "media_items", "editable_columns": ["saved", "status", "consumed_at"]}
    result = save_media(hub, binding, "film", {"status": "Not Started"}, {"saved": 1})
    assert result["state"] == "saved" and rows["film"]["saved"] == 1
    rows["film"].update(status="Finished", consumed_at=None)
    assert (
        save_media(hub, binding, "film", {"status": "Not Started"}, {"saved": 1})["state"]
        == "saved"
    )
    assert rows["film"]["status"] == "Finished" and rows["film"]["consumed_at"] is None
    assert sum(path == "/v1/rows/insert" for path, _ in calls) == 1
    assert not any(path in ("/v1/rows/push", "/v1/rows/patch") for path, _ in calls)


def test_existing_edits_are_revision_guarded_and_conflicts_never_fall_back():
    row = {
        "id": "film",
        "deleted_at": None,
        "updated_at": "original",
        "hub_at": "hub-revision",
        "status": "In Progress",
        "saved": 1,
        "consumed_at": "2026-01-01",
    }
    hub, rows, calls = fixture(row, patch_status=409)
    result = save_media(
        hub,
        {"table": "media_items", "editable_columns": ["consumed_at"]},
        "film",
        {},
        {"consumed_at": None},
    )
    assert result["state"] == "conflict" and rows["film"]["consumed_at"] == "2026-01-01"
    assert [p for p, _ in calls] == ["/v1/rows/pull", "/v1/rows/patch"]


def test_tombstone_or_forbidden_field_never_mutates():
    for row, values in [
        (
            {
                "id": "film",
                "deleted_at": "deleted",
                "updated_at": "old",
                "hub_at": "hub-revision",
                "saved": 1,
            },
            {"saved": 1},
        ),
        (None, {"status": "Finished"}),
    ]:
        hub, rows, calls = fixture(row)
        result = save_media(
            hub, {"table": "media_items", "editable_columns": ["saved"]}, "film", {}, values
        )
        assert result["state"] == "needs_review"
        assert not any(
            p in ("/v1/rows/insert", "/v1/rows/patch", "/v1/rows/push") for p, _ in calls
        )


def test_podcast_creation_uses_only_revision_bound_policy_without_generic_fallback():
    hub, rows, calls = fixture()
    url = "https://fixture.invalid/episode"
    binding = {"table": "media_items", "editable_columns": ["saved"], "create_only": True}
    initializer = {"url": url, "title": "Episode", "genres": ["Drama"]}
    assert save_media(hub, binding, url, initializer, {"saved": 1})["state"] == "needs_review"
    assert [path for path, _ in calls] == ["/v1/rows/pull"]
    calls.clear()
    policy = {"id": "fixture", "revision": "a" * 64}
    result = save_media(hub, {**binding, "create_policy": policy}, url, initializer, {"saved": 1})
    assert result["state"] == "saved" and rows[url]["saved"] == 1
    assert [path for path, _ in calls] == ["/v1/rows/pull", "/v1/rows/create", "/v1/rows/pull"]
    body = calls[1][1]
    assert body["policy"] == policy and body["sourceId"] == url
    assert body["target"] == {"kind": "generated", "id": url}
    assert body["values"] == {"url": url, "title": "Episode", "genres": '["Drama"]', "saved": 1}
