from unittest.mock import Mock

import pytest

from core.capture_identity import podcast_identity


URL = "https://open.spotify.com/episode/fixture"


def test_podcast_identity_preserves_legacy_tombstone_across_pages():
    hub = Mock()
    hub.post.side_effect = [
        {"rows": [], "next_cursor": "first"},
        {"rows": [{"id": "legacy", "url": URL + "/?si=origin", "deleted_at": "retired"}]},
    ]
    assert podcast_identity(hub, "podcast_episodes", URL + "?utm_source=share") == ("legacy", URL)
    assert hub.post.call_args.args == (
        "/v1/rows/pull",
        {
            "table": "podcast_episodes",
            "columns": ["id", "url", "deleted_at"],
            "limit": 200,
            "after": "first",
        },
    )


def test_podcast_identity_fails_closed_for_ambiguous_or_unverified_source():
    hub = Mock()
    hub.post.return_value = {
        "rows": [
            {"id": "one", "url": URL, "deleted_at": None},
            {"id": "two", "url": URL + "?ref=share", "deleted_at": None},
        ]
    }
    assert podcast_identity(hub, "podcast_episodes", URL) is None
    hub.reset_mock()
    assert (
        podcast_identity(
            hub, "podcast_episodes", "https://open.spotify.com.example/episode/fixture"
        )
        is None
    )
    hub.post.assert_not_called()
    hub.post.return_value = {"rows": [], "next_cursor": "repeated"}
    with pytest.raises(ValueError, match="cursor"):
        podcast_identity(hub, "podcast_episodes", URL)


def test_podcast_identity_uses_canonical_url_for_new_items():
    hub = Mock()
    hub.post.return_value = {"rows": []}
    assert podcast_identity(hub, "podcast_episodes", URL + "?si=tracking") == (URL, URL)
