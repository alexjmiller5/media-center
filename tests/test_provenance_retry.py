"""Retry behavior at the actual hub HTTP boundary, with durable synthetic state."""

import copy
import json

import httpx
import pytest
from fakehub import hub_reads

from core import pipeline
from core.hub import CachedHub, HubClient

CASES = [
    ("feeds", "articles", "feed_id", "articles"),
    ("tv_shows", "tv_episodes", "show_id", "episodes"),
    ("youtube_channels", "youtube_videos", "channel_id", "videos"),
]
PROFILE = "https://bsky.app/profile/did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"


def setup_source(source_table):
    if source_table == "feeds":
        return {"id": PROFILE, "fetch": "bluesky", "follow": 0}, PROFILE + "/post/item"
    if source_table == "tv_shows":
        return {"id": "source", "follow": 0}, "item"
    return {"id": "source", "uploads_playlist_id": "uploads", "backfilled": 1}, "item"


def upstream(request, item_id):
    if request.url.host == "public.api.bsky.app":
        return {
            "feed": [
                {
                    "post": {
                        "uri": "at://did:plc:aaaaaaaaaaaaaaaaaaaaaaaa/app.bsky.feed.post/item",
                        "author": {"did": "did:plc:aaaaaaaaaaaaaaaaaaaaaaaa"},
                        "record": {
                            "$type": "app.bsky.feed.post",
                            "text": "Post",
                            "createdAt": "2026-09-01T00:00:00Z",
                        },
                    }
                }
            ]
        }
    if request.url.host == "api.themoviedb.org":
        if "/season/" in request.url.path:
            return {"episodes": [{"id": item_id, "season_number": 1, "episode_number": 1}]}
        return {"seasons": [{"season_number": 1}]}
    if request.url.path.endswith("playlistItems"):
        return {"items": [{"snippet": {"resourceId": {"videoId": item_id}, "title": "Video"}}]}
    return {"items": [{"id": item_id, "contentDetails": {"duration": "PT45S"}}]}


def sync(source_table, http):
    # A fresh client and an empty cache simulate a new process whose saved cache was lost.
    hub = CachedHub(HubClient("https://hub.example", "synthetic-token", http))
    if source_table == "feeds":
        return pipeline.sync_feeds(hub, http)
    fn = pipeline.sync_tv if source_table == "tv_shows" else pipeline.sync_youtube
    return fn(hub, http, "synthetic-key")


def transport(state, item_id, intercept, pushes, paths=None):
    reads = hub_reads(state)

    def handler(request):
        if request.url.host != "hub.example":
            return httpx.Response(200, json=upstream(request, item_id))
        if (read := reads(request)) is not None:
            return read
        body = json.loads(request.content)
        table = body["table"]
        path = request.url.path
        assert path in ("/v1/rows/push", "/v1/rows/insert", "/v1/rows/patch")
        if paths is not None:
            paths.append((path, table))
        if path.endswith("patch"):
            assert table == "youtube_channels" and set(body["values"]) == {"backfilled"}
            row = next(r for r in state[table] if r["id"] == body["id"])
            # hub_reads synthesizes hub_at, so only updated_at is checked here.
            if row.get("updated_at") != body["expected_revision"]["updated_at"]:
                return httpx.Response(409)
            row.update(body["values"], updated_at=f"{row.get('updated_at')}+")
            revision = {"updated_at": row["updated_at"], "hub_at": None}
            return httpx.Response(200, json={"id": row["id"], "revision": revision})
        if path.endswith("push"):
            assert table == "youtube_channels" or (
                table == "tv_episodes"
                and all(
                    set(r) <= {"id", "updated_at", "air_date", "title", "runtime_min"}
                    for r in body["rows"]
                )
            ), "new items and edges must use insert"

        pushes.append(copy.deepcopy(body))
        response = intercept(body, False)
        if response is not None:
            return response
        stored = {row["id"]: row for row in state.get(table, [])}
        inserted, existing = [], []
        for row in body["rows"]:
            if path.endswith("push"):
                stored.setdefault(row["id"], {}).update(row)
            elif row["id"] in stored:
                existing.append(row["id"])
            else:
                stored[row["id"]] = dict(row)
                inserted.append(row["id"])
        state[table] = list(stored.values())
        response = intercept(body, True)
        result = (
            {"upserted": len(body["rows"]), "rejected": []}
            if path.endswith("push")
            else {"inserted": inserted, "existing": existing, "rejected": []}
        )
        return response if response is not None else httpx.Response(200, json=result)

    return httpx.MockTransport(handler)


@pytest.mark.parametrize(("source_table", "item_table", "parent", "counter"), CASES)
@pytest.mark.parametrize("failure", ["rejected", "edge-http", "edge-accepted-http", "restart"])
def test_missing_provenance_retries_from_stored_items_after_failure(
    source_table, item_table, parent, counter, failure
):
    source, item_id = setup_source(source_table)
    state = {source_table: [source]}
    pushes = []
    failing = True

    def intercept(body, persisted):
        if not failing:
            return None
        if failure == "restart" and body["table"] == item_table and persisted:
            raise SystemExit("synthetic process interruption")
        if body["table"] == "provenance":
            if failure == "rejected" and not persisted:
                return httpx.Response(
                    200,
                    json={
                        "inserted": [],
                        "existing": [],
                        "rejected": [{"id": row["id"]} for row in body["rows"]],
                    },
                )
            if (failure == "edge-http" and not persisted) or (
                failure == "edge-accepted-http" and persisted
            ):
                return httpx.Response(503)
        return None

    with httpx.Client(transport=transport(state, item_id, intercept, pushes)) as http:
        if failure == "restart":
            with pytest.raises(SystemExit):
                sync(source_table, http)
        else:
            first = sync(source_table, http)
            assert first[counter] == 1
            assert first["rejected"] == int(failure == "rejected")
            assert first["failed"] == int(failure != "rejected")
        assert len(state[item_table]) == 1
        # The source disappears; a retry must use stored relationships, not upstream.
        state[source_table] = []
        state[item_table][0].update(status="Finished", note="Keep edited note", saved=True)
        saved = copy.deepcopy(state[item_table])
        existing_edges = copy.deepcopy(state.get("provenance", []))
        failing = False
        second = sync(source_table, http)
        assert second[counter] == 0 and second["rejected"] == 0 and second["failed"] == 0
        assert state[item_table] == saved
        edges = state.get("provenance", [])
        assert len(edges) == 1
        assert edges[0]["id"] == f"{source_table}:{source['id']}:{item_table}:{item_id}"
        assert edges[0]["from_ref"] == saved[0][parent]
        assert edges[0]["to_ref"] == item_id
        assert edges[0]["rel"] == "imported_from"
        assert json.loads(edges[0]["detail"]) == {
            "created_row": int(failure == "edge-accepted-http")
        }
        if existing_edges:
            assert edges == existing_edges
        before = copy.deepcopy(pushes)
        assert sync(source_table, http)[counter] == 0
        assert pushes == before
    assert len([p for p in pushes if p["table"] == item_table]) == 1


@pytest.mark.parametrize(("source_table", "item_table", "parent", "counter"), CASES)
@pytest.mark.parametrize("deleted", [False, True])
@pytest.mark.parametrize("canonical", [False, True])
def test_repair_uses_stored_parent_and_preserves_items_and_existing_edges(
    source_table, item_table, parent, counter, deleted, canonical
):
    source, item_id = setup_source(source_table)
    owner = "https://owner.example/feed" if source_table == "feeds" else "stored-owner"
    items = [
        {"id": item_id, parent: owner, "status": "Finished", "note": "keep"},
        {"id": "manual", parent: None, "status": "Priority"},
        {"id": "deleted-item", parent: owner, "deleted_at": "2026-09-01T00:00:00.000Z"},
        {"id": "valid-edge", parent: owner, "status": "Finished"},
        {"id": "deleted-edge", parent: owner, "status": "Finished"},
    ]
    if deleted:
        items[0]["deleted_at"] = "2026-09-01T00:00:00.000Z"
    edges = [
        {
            # Edges written before soma's canonical id omit to_kind; both count as existing.
            "id": f"{source_table}:{owner}:{item_table + ':' if canonical else ''}{key}",
            "from_kind": source_table,
            "from_ref": owner,
            "to_kind": item_table,
            "to_ref": key,
            "rel": "imported_from",
            "detail": '{"keep":true}',
            "updated_at": "2026-09-01T00:00:00.000Z",
            "deleted_at": deleted,
        }
        for key, deleted in [("valid-edge", None), ("deleted-edge", "2026-09-02T00:00:00.000Z")]
    ]
    state = {
        source_table: [source],
        item_table: copy.deepcopy(items),
        "provenance": copy.deepcopy(edges),
    }
    pushes = []
    with httpx.Client(transport=transport(state, item_id, lambda *_: None, pushes)) as http:
        result = sync(source_table, http)
    assert result[counter] == 0
    assert result["failed"] == result["rejected"] == 0
    assert state[item_table] == items
    assert state["provenance"][:2] == edges
    if deleted:
        assert state["provenance"] == edges
        assert pushes == []
        return
    assert len(state["provenance"]) == 3
    repair = state["provenance"][-1]
    assert repair["from_ref"] == owner
    assert repair["to_ref"] == item_id
    assert json.loads(repair["detail"]) == {"created_row": 0}
    assert [p["table"] for p in pushes] == ["provenance"]


def test_repair_counts_rejection_before_later_chunk_http_failure_and_retries():
    items = [
        {"id": f"https://items.example/{i}", "feed_id": "https://owner.example/feed"}
        for i in range(201)
    ]
    state = {"feeds": [], "articles": copy.deepcopy(items)}
    pushes = []
    calls = 0

    def intercept(body, persisted):
        nonlocal calls
        assert body["table"] == "provenance"
        if persisted:
            return None
        calls += 1
        if calls == 1:
            state["provenance"] = copy.deepcopy(body["rows"][1:])
            return httpx.Response(
                200,
                json={
                    "inserted": [r["id"] for r in body["rows"][1:]],
                    "existing": [],
                    "rejected": [{"id": body["rows"][0]["id"]}],
                },
            )
        if calls == 2:
            return httpx.Response(503)
        return None

    with httpx.Client(transport=transport(state, "", intercept, pushes)) as http:
        assert sync("feeds", http) == {"feeds": 0, "articles": 0, "failed": 1, "rejected": 1}
        accepted = copy.deepcopy(state["provenance"])
        assert len(accepted) == 199
        assert sync("feeds", http) == {"feeds": 0, "articles": 0, "failed": 0, "rejected": 0}
    assert state["articles"] == items
    assert state["provenance"][:199] == accepted
    assert len(state["provenance"]) == 201
    assert len(pushes[-1]["rows"]) == 2
    assert all(json.loads(edge["detail"]) == {"created_row": 0} for edge in state["provenance"])


def narrow(base):
    """A credential without broad table reads: soma refuses every provenance read."""

    def handler(request):
        if request.url.path == "/v1/rows/pull" and any(
            item["table"] == "provenance" for item in json.loads(request.content)["batch"]
        ):
            return httpx.Response(403, json={"error": "insufficient scope"})
        return base.handle_request(request)

    return httpx.MockTransport(handler)


def legacy_state(source_table, item_table, parent):
    """One older item with an edge in the three-part shape, one older item with none."""
    source, _ = setup_source(source_table)
    owner = source["id"]
    return {
        source_table: [source],
        item_table: [{"id": "old-linked", parent: owner}, {"id": "old-unlinked", parent: owner}],
        "provenance": [
            {
                "id": f"{source_table}:{owner}:old-linked",
                "from_kind": source_table,
                "from_ref": owner,
                "to_kind": item_table,
                "to_ref": "old-linked",
                "rel": "imported_from",
            }
        ],
    }


@pytest.mark.parametrize(("source_table", "item_table", "parent", "counter"), CASES)
def test_narrow_credential_without_saved_edges_links_only_items_it_created(
    source_table, item_table, parent, counter
):
    _, item_id = setup_source(source_table)
    state = legacy_state(source_table, item_table, parent)
    legacy = copy.deepcopy(state["provenance"])
    with httpx.Client(transport=narrow(transport(state, item_id, lambda *_: None, []))) as http:
        out = sync(source_table, http)
    assert out[counter] == 1 and out["failed"] == 1 and out["rejected"] == 0
    assert state["provenance"][:1] == legacy
    owner = legacy[0]["from_ref"]
    (edge,) = state["provenance"][1:]
    assert edge["id"] == f"{source_table}:{owner}:{item_table}:{item_id}"
    assert json.loads(edge["detail"]) == {"created_row": 1}


@pytest.mark.parametrize(("source_table", "item_table", "parent", "counter"), CASES)
def test_saved_edges_let_a_narrow_credential_repair_without_duplicating_legacy_edges(
    source_table, item_table, parent, counter
):
    _, item_id = setup_source(source_table)
    state = legacy_state(source_table, item_table, parent)
    with httpx.Client(transport=transport(state, item_id, lambda *_: None, [])) as http:
        broad = CachedHub(HubClient("https://hub.example", "synthetic-token", http))
        broad.edge_ids(source_table)
        saved = copy.deepcopy(broad.state)
    with httpx.Client(transport=narrow(transport(state, item_id, lambda *_: None, []))) as http:
        hub = CachedHub(HubClient("https://hub.example", "synthetic-token", http), saved)
        if source_table == "feeds":
            out = pipeline.sync_feeds(hub, http)
        else:
            fn = pipeline.sync_tv if source_table == "tv_shows" else pipeline.sync_youtube
            out = fn(hub, http, "synthetic-key")
    assert out[counter] == 1 and out["failed"] == 0 and out["rejected"] == 0
    owner = state["provenance"][0]["from_ref"]
    created = {e["to_ref"]: json.loads(e["detail"]) for e in state["provenance"][1:]}
    assert created == {"old-unlinked": {"created_row": 0}, item_id: {"created_row": 1}}
    assert all(
        e["id"] == f"{source_table}:{owner}:{item_table}:{e['to_ref']}"
        for e in state["provenance"][1:]
    )
