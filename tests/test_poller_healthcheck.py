import http.client
from pathlib import Path
from types import SimpleNamespace

import pytest

from core import availability_sync, hub, pipeline

DESTINATION = "https://heartbeat.example.invalid/media-daily"


@pytest.fixture
def poller(monkeypatch, tmp_path):
    monkeypatch.syspath_prepend(str(Path(__file__).resolve().parents[1]))
    import app

    for key, value in {
        "SOMA_HUB_URL": "https://hub.example.invalid",
        "SOMA_HUB_TOKEN": "fixture",
        "TMDB_API_KEY": "fixture",
        "YOUTUBE_API_KEY": "fixture",
        "POLLER_HEALTHCHECK_URL": DESTINATION,
    }.items():
        monkeypatch.setenv(key, value)

    outcome = SimpleNamespace(
        summary={
            "boundaries": {"failed": 0, "conflicts": 0},
            "tv": {"shows": 2, "episodes": 0, "failed": 0, "rejected": 0},
            "youtube": {"channels": 1, "videos": 0, "failed": 0, "rejected": 0},
            "feeds": {"feeds": 1, "articles": 0, "failed": 0, "rejected": 0},
        },
        availability=None,
        availability_summary={
            "ready": 1,
            "region_missing": 1,
            "failed": 0,
            "skipped": 0,
            "unsupported_regions": 0,
        },
        config_fails=False,
        commit_fails=False,
        response_status=200,
    )
    events = []
    state_path = tmp_path / "poller.json.gz"

    def available_config():
        if outcome.config_fails:
            raise OSError("configuration unavailable")
        return outcome.availability

    def refresh_availability(_client, _http, _key, _config, available_state):
        events.append("availability")
        available_state["day"] = "fixture-day"
        return outcome.availability_summary

    def commit():
        assert hub.load_state(state_path)["rows"] == {"fixture": {}}
        if outcome.commit_fails:
            raise OSError("volume commit failed")
        events.append(("commit", hub.load_state(state_path)["availability"]))

    def connect(host, port, *, timeout):
        assert host == "heartbeat.example.invalid" and port is None and timeout <= 5

        def request(method, target):
            assert (method, target) == ("POST", "/media-daily")
            assert events[-1][0] == "commit"
            events.append("ping")

        return SimpleNamespace(
            request=request,
            getresponse=lambda: SimpleNamespace(status=outcome.response_status),
            close=lambda: None,
        )

    monkeypatch.setattr(app, "STATE_FILE", state_path)
    monkeypatch.setattr(app, "state", SimpleNamespace(commit=commit))
    monkeypatch.setattr(
        hub,
        "HubClient",
        lambda *args: SimpleNamespace(
            availability_config=available_config,
            poller_scopes=set,
            episode_stills_enabled=lambda _: False,
            podcast_ingestion_enabled=lambda _: False,
        ),
    )
    monkeypatch.setattr(
        hub, "CachedHub", lambda *args, **kwargs: SimpleNamespace(state={"rows": {"fixture": {}}})
    )
    monkeypatch.setattr(pipeline, "run_daily", lambda *_: outcome.summary.copy())
    monkeypatch.setattr(availability_sync, "refresh", refresh_availability)
    monkeypatch.setattr(http.client, "HTTPSConnection", connect)
    return SimpleNamespace(
        outcome=outcome,
        events=events,
        run=app.daily.get_raw_f(),
        main=app.main,
        app=app,
    )


def test_poll_pings_after_durable_commit_even_when_sources_have_no_new_outputs(poller):
    poller.run()
    assert poller.events == [("commit", {}), "ping"]


@pytest.mark.parametrize(
    "condition",
    [
        "missing-result",
        "request-failed",
        "rejected",
        "podcast-failed",
        "configuration-unavailable",
        "stale-region",
    ],
)
def test_a_partial_poll_keeps_its_results_withholds_the_heartbeat_and_fails(poller, condition):
    if condition == "missing-result":
        del poller.outcome.summary["feeds"]
    elif condition == "request-failed":
        poller.outcome.summary["youtube"]["failed"] = 1
    elif condition == "rejected":
        poller.outcome.summary["tv"]["rejected"] = 1
    elif condition == "podcast-failed":
        poller.outcome.summary["podcasts"] = {"failed": 1, "rejected": 0}
    elif condition == "configuration-unavailable":
        poller.outcome.config_fails = True
    elif condition == "stale-region":
        poller.outcome.availability = {"availability": True}
        poller.outcome.availability_summary["unsupported_regions"] = 1
    # The run still fails as a whole, so Modal sends its failure email.
    with pytest.raises(RuntimeError, match="Poller run incomplete"):
        poller.run()
    assert "ping" not in poller.events
    assert poller.events[-1][0] == "commit"


def test_active_availability_refresh_is_also_committed_before_pinging(poller):
    poller.outcome.availability = {"availability": True}
    assert poller.run()["availability"]["ready"] == 1
    assert poller.events == ["availability", ("commit", {"day": "fixture-day"}), "ping"]


def test_failed_volume_commit_never_pings(poller):
    poller.outcome.commit_fails = True
    with pytest.raises(OSError, match="volume commit failed"):
        poller.run()
    assert "ping" not in poller.events


def test_heartbeat_transport_error_does_not_fail_the_poll(poller, capsys):
    poller.outcome.response_status = 503
    assert poller.run()["tv"]["failed"] == 0
    assert poller.events[-1] == "ping"
    assert DESTINATION not in capsys.readouterr().out


def test_manual_run_does_not_ping(poller):
    poller.run(manual=True)
    assert poller.events == [("commit", {})]


def test_existing_cli_selects_the_manual_path(poller, monkeypatch):
    calls = []
    monkeypatch.setattr(
        poller.app, "daily", SimpleNamespace(remote=lambda **kwargs: calls.append(kwargs))
    )
    poller.main()
    assert calls == [{"manual": True}]


def test_unconfigured_heartbeat_leaves_poll_alone(poller, monkeypatch):
    monkeypatch.delenv("POLLER_HEALTHCHECK_URL")
    poller.run()
    assert poller.events == [("commit", {})]
