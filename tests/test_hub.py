import json

import httpx
import pytest

from core.hub import HubClient, imported_from, now_iso


def make_client(handler):
    transport = httpx.MockTransport(handler)
    return HubClient("https://hub.example", "lt_test", http=httpx.Client(transport=transport))


def test_now_iso_is_utc_with_millis():
    s = now_iso()
    assert s.endswith("Z") and len(s) == 24 and s[19] == "."


def test_post_sends_the_token_and_raises_on_http_errors():
    seen = {}

    def handler(request):
        seen["url"], seen["headers"] = str(request.url), request.headers
        seen["body"] = json.loads(request.content)
        return httpx.Response(200 if seen["body"] else 503, json={"ok": 1})

    client = make_client(handler)
    assert client.url == "https://hub.example"
    assert client.post("/v1/cursor", {"tables": ["feeds"]}) == {"ok": 1}
    assert seen["url"] == "https://hub.example/v1/cursor"
    assert seen["headers"]["authorization"] == "Bearer lt_test"
    assert seen["headers"]["user-agent"].startswith("media-center/")
    with pytest.raises(httpx.HTTPStatusError):
        client.post("/v1/cursor", {})


def test_push_sends_sorted_column_union_and_returns_result():
    seen = {}

    def handler(request):
        seen["body"] = json.loads(request.content)
        return httpx.Response(200, json={"upserted": 2, "rejected": []})

    out = make_client(handler).push(
        "youtube_videos", [{"id": "v1", "title": "T"}, {"id": "v2", "status": "Not Started"}]
    )
    assert out == {"upserted": 2, "rejected": []}
    assert seen["body"]["table"] == "youtube_videos"
    assert seen["body"]["columns"] == ["id", "status", "title"]
    assert seen["body"]["rows"][0] == {"id": "v1", "title": "T"}


def test_push_empty_makes_no_request():
    def handler(request):  # pragma: no cover - must not be called
        raise AssertionError("no request expected")

    assert make_client(handler).push("youtube_videos", []) == {"upserted": 0, "rejected": []}


def test_push_raises_on_http_error():
    client = make_client(lambda request: httpx.Response(500, text="boom"))
    with pytest.raises(httpx.HTTPStatusError):
        client.push("youtube_videos", [{"id": "v1"}])


def test_patch_sends_one_revision_guarded_edit():
    seen = {}
    revision = {"updated_at": "2026-01-01T00:00:00.000Z", "hub_at": None}

    def handler(request):
        seen["path"] = request.url.path
        seen["body"] = json.loads(request.content)
        return httpx.Response(200, json={"id": "s1", "revision": revision})

    out = make_client(handler).patch("feeds", "s1", {"feed_since": "x"}, revision)
    assert out == {"id": "s1", "revision": revision}
    assert seen == {
        "path": "/v1/rows/patch",
        "body": {
            "table": "feeds",
            "id": "s1",
            "values": {"feed_since": "x"},
            "expected_revision": revision,
        },
    }
    client = make_client(lambda request: httpx.Response(409, json={"error": "revision_conflict"}))
    with pytest.raises(httpx.HTTPStatusError):
        client.patch("feeds", "s1", {"feed_since": "x"}, revision)


def test_imported_from_row_shape():
    row = imported_from("youtube_channels", "UC123", "youtube_videos", "abc")
    assert row["id"] == "youtube_channels:UC123:youtube_videos:abc"  # soma's canonical edge id
    assert row["from_kind"] == "youtube_channels" and row["from_ref"] == "UC123"
    assert row["to_kind"] == "youtube_videos" and row["to_ref"] == "abc"
    assert row["rel"] == "imported_from"
    assert row["asserted_by"] == "script:media-center"
    assert json.loads(row["detail"]) == {"created_row": 1}
    assert row["field"] is None
    assert row["updated_at"].endswith("Z")


@pytest.mark.parametrize(
    ("scopes", "enabled"),
    [
        (["tables:write:tv_episodes"], False),
        (["tables:read:tv_episodes:still_url"], False),
        (["tables:read:tv_episodes:still_url", "tables:write:tv_episodes"], True),
        (None, False),
    ],
)
def test_episode_stills_requires_the_exact_optional_grants(scopes, enabled):
    def handler(request):
        assert request.method == "GET" and request.url.path == "/v1/session"
        return httpx.Response(200, json={"scopes": scopes})

    assert make_client(handler).episode_stills_enabled() is enabled


def test_podcast_ingestion_requires_all_projected_reads_and_release_write():
    columns = {
        "podcast_sources": ["id", "hub_at", "deleted_at", "rss_url"],
        "podcast_releases": [
            "id",
            "hub_at",
            "deleted_at",
            "source_id",
            "title",
            "url",
            "published_at",
        ],
    }
    scopes = {
        f"tables:read:{table}:{column}" for table, fields in columns.items() for column in fields
    }
    scopes.add("tables:write:podcast_releases")

    def handler(request):
        assert request.url.path == "/v1/session"
        return httpx.Response(200, json={"scopes": sorted(scopes)})

    client = make_client(handler)
    assert client.podcast_ingestion_enabled()
    scopes.remove("tables:read:podcast_releases:published_at")
    assert not client.podcast_ingestion_enabled()


def test_read_queries_back_off_on_hub_overload(mocker):
    sleep = mocker.patch("core.hub.time.sleep")
    calls = []

    def handler(request):
        calls.append(request.url.path)
        if len(calls) < 3:
            return httpx.Response(
                503, headers={"retry-after": "10"}, json={"error": "hub overloaded"}
            )
        return httpx.Response(200, json={"rows": []})

    assert make_client(handler).post("/v1/rows/query", {"table": "t"}) == {"rows": []}
    assert len(calls) == 3 and [c.args[0] for c in sleep.call_args_list] == [10, 10]


def test_writes_and_persistent_overload_still_raise(mocker):
    mocker.patch("core.hub.time.sleep")
    calls = []

    def handler(request):
        calls.append(request.url.path)
        return httpx.Response(503, headers={"retry-after": "1"}, json={"error": "hub overloaded"})

    client = make_client(handler)
    with pytest.raises(httpx.HTTPStatusError):
        client.post("/v1/rows/push", {})
    assert calls == ["/v1/rows/push"]
    with pytest.raises(httpx.HTTPStatusError):
        client.post("/v1/rows/query", {})
    assert calls.count("/v1/rows/query") == 6
