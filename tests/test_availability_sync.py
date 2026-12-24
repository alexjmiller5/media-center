import copy
import json

import pytest

from core import availability_sync


def binding(table, **fields):
    return {
        "table": table,
        "fields": {
            "id": "id",
            "updatedAt": "updated_at",
            "hubAt": "hub_at",
            "deletedAt": "deleted_at",
            **fields,
        },
    }


def bindings():
    return {
        "regions": binding("countries", name="label", requestedAt="requested"),
        "providers": binding("suppliers", name="label", logoPath="image", checkedAt="seen"),
        "snapshots": binding(
            "snapshots",
            movieID="film",
            showID="series",
            region="country",
            checkedAt="seen",
            result="state",
            sourceURL="link",
        ),
        "offers": binding(
            "offers",
            availabilityID="snapshot",
            providerID="supplier",
            offerType="kind",
            displayPriority="priority",
        ),
    }


class Store:
    def __init__(self):
        self.tables = {}
        self.calls = []
        self.reject = None
        self.corrupt_offers = False

    def insert(self, table, rows):
        self.calls.append(("insert", table, copy.deepcopy(rows)))
        known = self.tables.setdefault(table, [])
        inserted = []
        existing = []
        rejected = []
        for row in rows:
            if table == self.reject:
                rejected.append({"id": row["id"]})
                continue
            if any(r["id"] == row["id"] for r in known):
                existing.append(row["id"])
            else:
                known.append(copy.deepcopy(row))
                inserted.append(row["id"])
        return {"inserted": inserted, "existing": existing, "rejected": rejected}

    def push(self, table, rows):
        self.calls.append(("push", table, copy.deepcopy(rows)))
        for row in rows:
            known = self.tables.setdefault(table, [])
            old = next((r for r in known if r["id"] == row["id"]), None)
            if old is None:
                known.append(copy.deepcopy(row))
            else:
                old.update(copy.deepcopy(row))
        return {"upserted": len(rows), "rejected": []}

    def post(self, path, body):
        assert path == "/v1/rows/query"

        def match(row, p):
            if "and" in p:
                return all(match(row, x) for x in p["and"])
            if p["op"] == "is_null":
                return (row.get(p["column"]) is None) == p["value"]
            if p["op"] == "in":
                return row.get(p["column"]) in p["value"]
            return row.get(p["column"]) == p["value"]

        rows = [r for r in self.tables.get(body["table"], []) if match(r, body["filter"])]
        for order in reversed(body.get("order", [])):
            rows.sort(
                key=lambda r: r.get(order["column"]) or "", reverse=order["direction"] == "desc"
            )
        rows = rows[: body.get("limit", 200)]
        if body["table"] == "offers" and self.corrupt_offers:
            rows = []
        return {"rows": [{c: r.get(c) for c in body["columns"]} for r in rows], "next_cursor": None}


def ready():
    return {
        "result": "Ready",
        "source_url": "https://www.themoviedb.org/movie/123/watch",
        "providers": [{"id": "8", "name": "Provider", "logo_path": None}],
        "offers": [{"provider_id": "8", "offer_type": "Rent", "display_priority": 2}],
    }


def publish(hub):
    return availability_sync.publish(
        hub,
        bindings(),
        "movie",
        "123",
        "US",
        "2026-12-02T12:00:00.000Z",
        ready(),
        "raw/synthetic/response.json",
    )


def test_ready_publication_requires_complete_offers_and_proof_and_replays_without_writes():
    hub = Store()
    sid = publish(hub)
    snapshot = hub.tables["snapshots"][0]
    assert snapshot["state"] == "Ready" and snapshot["film"] == "123" and snapshot["series"] is None
    assert hub.tables["offers"][0]["snapshot"] == sid
    proof = hub.tables["provenance"][0]
    assert proof["from_ref"] == "raw/synthetic/response.json"
    assert json.loads(proof["detail"])["offer_manifest"][0]["offer_type"] == "Rent"
    assert hub.calls[-1][0:2] == ("push", "snapshots")
    hub.calls = []
    assert publish(hub) == sid and hub.calls == []


@pytest.mark.parametrize("rejected", ["offers", "provenance"])
def test_rejected_offer_or_proof_never_publishes_ready(rejected):
    hub = Store()
    hub.reject = rejected
    with pytest.raises(availability_sync.PublicationError):
        publish(hub)
    assert hub.tables["snapshots"][0]["state"] == "Staging"


def test_offer_readback_is_required_even_when_insert_acknowledges_every_id():
    hub = Store()
    hub.corrupt_offers = True
    with pytest.raises(availability_sync.PublicationError):
        publish(hub)
    assert hub.tables["snapshots"][0]["state"] == "Staging"


def test_error_attempt_preserves_existing_success_and_all_user_tables():
    hub = Store()
    first = publish(hub)
    saved = copy.deepcopy(hub.tables)
    availability_sync.publish(
        hub,
        bindings(),
        "movie",
        "123",
        "US",
        "2026-12-03T12:00:00.000Z",
        {"result": "Error", "source_url": None, "providers": [], "offers": []},
        None,
    )
    assert hub.tables["snapshots"][0] == saved["snapshots"][0]
    assert hub.tables["snapshots"][1]["state"] == "Error"
    assert hub.tables["snapshots"][1]["id"] != first
    assert set(hub.tables) == {"snapshots", "suppliers", "offers", "provenance"}


@pytest.mark.parametrize("flaky", [False, True])
def test_daily_refresh_covers_saved_movies_and_every_live_show_retry_safe(flaky, monkeypatch):
    pauses = []
    monkeypatch.setattr(availability_sync.time, "sleep", pauses.append)
    import httpx
    from core.hub import HubClient
    from fakehub import hub_reads

    state = Store()
    state.tables.update(
        {
            "countries": [
                {"id": "US", "label": "Country", "requested": "2026-12-01T00:00:00.000Z"},
                {"id": "CA", "label": "Other", "requested": None},
                {"id": "GB", "label": "Withdrawn", "requested": "2026-12-01T00:00:00.000Z"},
            ],
            "films": [{"id": "123", "queued": 1}, {"id": "456", "queued": 0}],
            "series": [
                {"id": "77", "queued": 0, "tracked": 0},
                {"id": "78", "queued": 0, "tracked": 0, "deleted_at": "2026-11-01T00:00:00.000Z"},
            ],
        }
    )
    reads = hub_reads(state.tables)
    seen = []
    originals = {}
    failed_once = set()

    def handle(request):
        if request.url.host == "hub.example":
            if request.method == "GET" and request.url.path.startswith("/v1/files/"):
                return httpx.Response(200, content=originals[request.url.path])
            if request.method == "PUT":
                originals[request.url.path] = request.content
                return httpx.Response(200, json={"ok": True})
            if flaky and request.url.path == "/v1/rows/query" and "query" not in failed_once:
                # The hub answers 409 "query unavailable" while it sheds load.
                failed_once.add("query")
                return httpx.Response(409, json={"error": "query unavailable"})
            result = reads(request)
            if result is not None:
                return result
            body = json.loads(request.content)
            if request.url.path == "/v1/rows/push":
                return httpx.Response(200, json=state.push(body["table"], body["rows"]))
            if request.url.path == "/v1/rows/insert":
                if flaky and body["table"] == "offers" and body["table"] not in failed_once:
                    # One transient hub failure mid-publication: the item is retried, not failed.
                    failed_once.add(body["table"])
                    return httpx.Response(503, json={"error": "hub overloaded"})
                return httpx.Response(200, json=state.insert(body["table"], body["rows"]))
            return httpx.Response(200, json=state.post(request.url.path, body))
        seen.append(request.url.path)
        if request.url.path.endswith("/regions"):
            return httpx.Response(
                200,
                content=b'{"results":[{"iso_3166_1":"US","english_name":"Country"},{"iso_3166_1":"CA","english_name":"Other"}]}',
            )
        if request.url.path == "/3/tv/77/watch/providers":
            return httpx.Response(
                200,
                content=b'{"id":77,"results":{"US":{"link":"https://www.themoviedb.org/tv/77/watch","flatrate":[{"provider_id":9,"provider_name":"Other","display_priority":0}]}}}',
            )
        assert request.url.path == "/3/movie/123/watch/providers"
        return httpx.Response(
            200,
            content=b'{"id":123,"results":{"US":{"link":"https://www.themoviedb.org/movie/123/watch","rent":[{"provider_id":8,"provider_name":"Provider","display_priority":0}]}}}',
        )

    http = httpx.Client(transport=httpx.MockTransport(handle))
    hub = HubClient("https://hub.example", "dummy", http)
    config = {
        "availability": bindings(),
        "availabilityItems": {
            "movie": binding("films", saved="queued"),
            "tvShow": binding("series", saved="queued", follow="tracked"),
        },
        "availabilityArchivePrefix": "raw/synthetic/",
    }
    cache = {}
    out = availability_sync.refresh(
        hub, http, "dummy", config, cache, stamp="2026-12-02T12:00:00.000Z"
    )
    assert out["ready"] == 2 and out["failed"] == 0
    assert pauses == ([availability_sync.RETRY_PAUSE] * 2 if flaky else [])
    assert out["unsupported_regions"] == 1
    assert len(state.tables["snapshots"]) == 2
    if not flaky:
        # Both titles travel in one hub call per step, not one publication each.
        writes = [c[:2] for c in state.calls if c[1] in ("snapshots", "offers")]
        assert writes == [("insert", "snapshots"), ("insert", "offers"), ("push", "snapshots")]
    assert "/3/tv/78/watch/providers" not in seen
    assert state.tables["snapshots"][0]["country"] == "US"
    assert state.tables["countries"][0]["requested"] == "2026-12-01T00:00:00.000Z"
    assert originals and any(b'"id":123' in body for body in originals.values())
    before = copy.deepcopy(state.tables["snapshots"])
    seen.clear()
    out = availability_sync.refresh(
        hub, http, "dummy", config, cache, stamp="2026-12-02T13:00:00.000Z"
    )
    assert out["ready"] == 0 and out["skipped"] == 2
    assert state.tables["snapshots"] == before
    assert not any("/movie/" in path or "/tv/" in path for path in seen)


def test_missing_country_observation_keeps_its_retained_source_evidence():
    hub = Store()
    sid = availability_sync.publish(
        hub,
        bindings(),
        "movie",
        "123",
        "CA",
        "2026-12-02T12:00:00.000Z",
        {"result": "Region Missing", "source_url": None, "providers": [], "offers": []},
        "raw/synthetic/missing.json",
    )
    assert hub.tables["provenance"][0]["to_ref"] == sid
    assert hub.tables["provenance"][0]["from_ref"] == "raw/synthetic/missing.json"


def test_latest_observation_query_does_not_walk_older_history():
    class Latest:
        def post(self, path, body):
            assert "cursor" not in body
            return {"rows": [{"id": "latest"}], "next_cursor": "older"}

    assert availability_sync.query(Latest(), bindings()["snapshots"], [], limit=1) == [
        {"id": "latest"}
    ]


def test_publish_many_publishes_a_list_in_one_round_and_refuses_all_when_one_offer_is_missing():
    entries = [
        ("movie", "123", "US", ready(), "raw/synthetic/a.json"),
        ("tv", "77", "US", ready(), "raw/synthetic/b.json"),
        (
            "movie",
            "9",
            "US",
            {"result": "Region Missing", "source_url": None, "providers": [], "offers": []},
            "raw/synthetic/c.json",
        ),
    ]
    stamp = "2026-12-02T12:00:00.000Z"
    hub = Store()
    sids = availability_sync.publish_many(hub, bindings(), stamp, entries)
    assert len(set(sids)) == 3
    assert sorted(r["state"] for r in hub.tables["snapshots"]) == [
        "Ready",
        "Ready",
        "Region Missing",
    ]
    assert {r["snapshot"] for r in hub.tables["offers"]} == set(sids[:2])
    assert [c[:2] for c in hub.calls if c[1] == "offers"] == [("insert", "offers")]
    assert {p["to_ref"] for p in hub.tables["provenance"]} >= set(sids)
    hub.calls = []
    assert availability_sync.publish_many(hub, bindings(), stamp, entries) == sids
    assert hub.calls == []

    broken = Store()
    real = broken.post

    def drop_one(path, body):
        page = real(path, body)
        if body["table"] == "offers":
            page["rows"] = page["rows"][:1]
        return page

    broken.post = drop_one
    with pytest.raises(availability_sync.PublicationError):
        availability_sync.publish_many(broken, bindings(), stamp, entries)
    assert "Ready" not in {r["state"] for r in broken.tables["snapshots"]}
