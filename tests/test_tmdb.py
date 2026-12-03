import json
from pathlib import Path

import httpx

from core import tmdb

FIX = Path(__file__).parent / "fixtures"


def fixture(name):
    return json.loads((FIX / name).read_text())


def test_show_hits_tv_endpoint_with_key():
    seen = {}

    def handler(request):
        seen["url"] = str(request.url)
        return httpx.Response(200, json=fixture("tmdb_tv.json"))

    http = httpx.Client(transport=httpx.MockTransport(handler))
    data = tmdb.show("76479", "KEY", http)
    assert data["id"] == 76479
    assert seen["url"].startswith("https://api.themoviedb.org/3/tv/76479?")
    assert "api_key=KEY" in seen["url"]


def test_season_numbers_includes_every_listed_season():
    assert tmdb.season_numbers(fixture("tmdb_tv.json")) == sorted(
        s["season_number"] for s in fixture("tmdb_tv.json")["seasons"]
    )


def test_season_episodes_returns_the_episodes_list():
    http = httpx.Client(
        transport=httpx.MockTransport(
            lambda r: httpx.Response(200, json=fixture("tmdb_season.json"))
        )
    )
    eps = tmdb.season_episodes("76479", 1, "KEY", http)
    assert len(eps) == 3 and eps[0]["episode_number"] == 1


def test_episode_rows_shape():
    rows = tmdb.episode_rows("76479", fixture("tmdb_season.json")["episodes"])
    first = fixture("tmdb_season.json")["episodes"][0]
    assert rows[0]["id"] == str(first["id"])
    assert rows[0]["show_id"] == "76479"
    assert rows[0]["season"] == first["season_number"]
    assert rows[0]["episode"] == first["episode_number"]
    assert rows[0]["title"] == first["name"]
    assert rows[0]["air_date"] == first["air_date"]
    assert rows[0]["runtime_min"] == first["runtime"]
    assert rows[0]["status"] == "Not Started"
    assert rows[0]["updated_at"].endswith("Z")


def test_episode_stills_are_opt_in_and_use_only_tmdb_paths():
    episode = fixture("tmdb_season.json")["episodes"][0]
    rows = tmdb.episode_rows(
        "76479",
        [
            {**episode, "still_path": "/episodeFrame.jpg"},
            {**episode, "still_path": None},
            {**episode, "still_path": "//evil.test/episode.jpg"},
        ],
        include_stills=True,
    )
    assert [row["still_url"] for row in rows] == [
        "https://image.tmdb.org/t/p/w300/episodeFrame.jpg",
        None,
        None,
    ]
    assert "still_url" not in tmdb.episode_rows("76479", [episode])[0]


def test_capture_identity_checks_exact_title_and_keeps_year_when_toggling_article():
    queries = []

    def handler(request):
        assert request.url.path == "/3/search/movie"
        title = request.url.params["query"]
        queries.append(title)
        return httpx.Response(
            200,
            json={
                "results": []
                if title.startswith("The ")
                else [
                    {"title": "Fixture", "release_date": "1995-02-01", "id": 11},
                    {"title": "Fixture", "release_date": "2009-01-01", "id": 12},
                    {"title": "Fixture 2", "release_date": "1995-02-01", "id": 13},
                ]
            },
        )

    with httpx.Client(transport=httpx.MockTransport(handler)) as http:
        assert tmdb.capture_identity("movie", "The Fixture (1995)", "KEY", http) == "11"
        assert queries == ["The Fixture", "Fixture"]
        assert tmdb.capture_identity("movie", "Fixture", "KEY", http) is None
        assert tmdb.capture_identity("movie", "The Fixture (2000)", "KEY", http) is None
