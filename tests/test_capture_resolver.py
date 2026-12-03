from unittest.mock import Mock

from core.capture_resolver import CaptureResolver


def fixture(*, fields=None, confirm=False, item=None):
    hub = Mock()
    hub.read_row.return_value = {
        "id": "42",
        "deleted_at": None,
        "status": "Old",
        "note": "keep",
        "updated_at": "old",
        "hub_at": "hub",
    }
    hub.patch.return_value = {"id": "42", "revision": {"updated_at": "new", "hub_at": "new"}}
    identify = Mock(return_value=item or ("42", {"status": "Not Started"}))
    binding = {
        "table": "movies",
        "fields": {"status": "status", "note": "note"},
        "confirm": confirm,
    }
    resolver = CaptureResolver(
        hub,
        {"movies": binding},
        lambda _: {
            "category": "movies",
            "title": "Fixture (1995)",
            "fields": fields or {},
        },
        {"movies": identify},
    )
    return resolver, hub, identify


def test_resolver_preserves_explicit_clear_and_checkpoints_exact_request():
    resolver, hub, identify = fixture(fields={"status": "Inferred", "note": "Inferred"})
    checkpoint = Mock()
    result = resolver(
        {
            "input": {"text": "Fixture"},
            "intent": "record_consumption",
            "fields": {"status": "Finished", "note": None},
        },
        ["movies"],
        ["status", "note"],
        checkpoint=checkpoint,
    )
    assert result["item"] == {"kind": "movie", "id": "42"}
    assert result["state"] == "saved"
    identify.assert_called_once_with("Fixture (1995)")
    checkpoint.assert_called_once_with(
        {
            "table": "movies",
            "identity": "42",
            "values": {"status": "Finished", "note": None},
            "kind": "movie",
        }
    )
    hub.patch.assert_called_once_with(
        "movies", "42", {"status": "Finished", "note": None}, {"updated_at": "old", "hub_at": "hub"}
    )


def test_resolver_refuses_ungranted_inference_and_respects_confirmation():
    for fields, confirm in [({"note": "ungranted"}, False), ({"status": "Finished"}, True)]:
        resolver, hub, _ = fixture(fields=fields, confirm=confirm)
        result = resolver(
            {"input": {"text": "Fixture"}, "intent": "record_consumption"},
            ["movies"],
            ["status"],
            checkpoint=Mock(),
        )
        assert result["state"] == "needs_review"
        assert not hub.mock_calls


def test_explicit_source_url_cannot_be_replaced_by_interpretation():
    resolver, hub, identify = fixture()
    resolver.interpret = lambda _: {
        "category": "movies",
        "url": "https://fixture.invalid/model-substitution",
        "fields": {},
    }
    url = "https://fixture.invalid/original"
    result = resolver(
        {"input": {"url": url}, "intent": "record_consumption"},
        ["movies"],
        ["status"],
        checkpoint=Mock(),
    )
    assert result["state"] == "saved"
    identify.assert_called_once_with(url)
    hub.patch.assert_not_called()


def test_podcast_resolver_uses_original_url_and_preserves_legacy_row():
    hub = Mock()
    url = "https://open.spotify.com/episode/fixture"
    hub.post.return_value = {"rows": [{"id": "legacy", "url": url, "deleted_at": None}]}
    hub.read_row.return_value = {
        "id": "legacy",
        "deleted_at": None,
        "saved": 1,
        "updated_at": "old",
        "hub_at": "hub",
    }
    resolver = CaptureResolver(
        hub,
        {"podcasts": {"table": "podcast_episodes", "fields": {"saved": "saved"}}},
        lambda _: {
            "category": "podcasts",
            "url": "https://example.invalid/replaced",
            "metadata": {"title": "Episode", "podcast": "Show"},
        },
        {},
    )
    result = resolver(
        {"input": {"url": url + "?si=tracker"}, "intent": "save"},
        ["podcasts"],
        ["saved"],
        checkpoint=Mock(),
    )
    assert result["item"] == {"kind": "podcastEpisode", "id": "legacy"}
    hub.insert.assert_not_called()
    hub.patch.assert_not_called()
