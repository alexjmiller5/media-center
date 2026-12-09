"""Modal deployment shim - ALL infrastructure lives here, as code.

Business logic stays in src/core/ (plain Python, no Modal imports). This
file maps it onto Modal: image, secrets, state volume, one daily cron. No HTTP
endpoints: nothing calls this app.
"""

from pathlib import Path

import modal

APP_NAME = "media-center"  # also the Modal secret name (see justfile sync-secrets)

app = modal.App(APP_NAME)

image = (
    modal.Image.debian_slim(python_version="3.13")
    .uv_sync(extra_options="--no-dev")
    .add_local_dir("src/core", remote_path="/root/core", ignore=["**/__pycache__"])
)

secrets = [modal.Secret.from_name(APP_NAME)]
# The poller's own copy of the hub tables it reads (core.hub.CachedHub state).
state = modal.Volume.from_name(f"{APP_NAME}-state", create_if_missing=True)
STATE_FILE = Path("/state/hub-cache.json.gz")


def _run(*, scheduled: bool) -> dict:
    import httpx

    from core.config import Settings
    from core.hub import CachedHub, HubClient, load_state, save_state
    from core.pipeline import incomplete_stages, run_daily
    from core.availability_sync import refresh as refresh_availability

    def save(cache: dict) -> None:
        save_state(STATE_FILE, {**cache, "availability": availability_state})
        state.commit()

    settings = Settings()
    loaded = load_state(STATE_FILE)
    availability_state = loaded.get("availability", {})
    client = HubClient(settings.soma_hub_url, settings.soma_hub_token)
    scopes = client.poller_scopes()
    hub = CachedHub(
        client,
        loaded,
        episode_stills=client.episode_stills_enabled(scopes),
        podcasts=client.podcast_ingestion_enabled(scopes),
    )
    with httpx.Client(
        timeout=30, follow_redirects=True, headers={"User-Agent": "media-center/0.2"}
    ) as http:
        result = run_daily(hub, http, settings, save)
        availability_expected = False
        try:
            config = client.availability_config()
            availability_expected = bool(config and config.get("availability"))
            if availability_expected:
                result["availability"] = refresh_availability(
                    client, http, settings.tmdb_api_key, config, availability_state
                )
        except Exception as error:
            result["availability"] = {"failed": 1, "error": type(error).__name__}
        finally:
            save(hub.state)

    if scheduled and (url := settings.poller_healthcheck_url.get_secret_value()):
        incomplete = incomplete_stages(result, availability_expected=availability_expected)
        if incomplete:
            print(f"Poller heartbeat withheld for {', '.join(incomplete)}")
        else:
            _ping_poller(url)
    return result


def _ping_poller(url: str) -> None:
    from contextlib import closing
    from http.client import HTTPException, HTTPSConnection
    from urllib.parse import urlsplit

    try:
        check = urlsplit(url)
        if check.scheme != "https" or not check.hostname:
            raise ValueError("poller healthcheck requires an HTTPS URL")
        target = check.path or "/"
        if check.query:
            target += "?" + check.query
        # The check URL is a credential. This transport does not log it or follow redirects.
        with closing(HTTPSConnection(check.hostname, check.port, timeout=5)) as connection:
            connection.request("POST", target)
            if not 200 <= connection.getresponse().status < 300:
                raise HTTPException("poller healthcheck rejected the heartbeat")
    except (OSError, HTTPException, ValueError):
        print("Poller Healthchecks.io heartbeat failed")


# Cron slot 3 of the Starter plan's 5 (birthday-reminders, notion-automations
# hold the other two). 09:30 UTC daily; the first run backfills every channel
# and show, which exceeds an hour - hence the 6h timeout.
@app.function(
    image=image,
    secrets=secrets,
    volumes={"/state": state},
    schedule=modal.Cron("30 9 * * *"),
    timeout=21600,
)
def daily(manual: bool = False) -> dict:
    return _run(scheduled=not manual)


@app.local_entrypoint()
def main() -> None:
    """One run on Modal, on demand: `uv run modal run app.py`."""
    print(daily.remote(manual=True))


# Capture receipt state has its own volume and one writer, separate from poller state.
capture_state = modal.Volume.from_name(f"{APP_NAME}-capture-state", create_if_missing=True)


@app.function(
    image=image,
    volumes={"/capture-state": capture_state},
    max_containers=1,
    timeout=60,
)
def capture_receipt_operator(operation: str, payload: list):
    """Private Modal operator function. There is no public import endpoint."""
    from core.capture_service import restore_saved_receipts
    from core.capture_store import CaptureStore

    store = CaptureStore("/capture-state/receipts", capture_state.commit)
    if operation == "restore_saved":
        return restore_saved_receipts(store, payload)
    if operation == "readback" and isinstance(payload, list) and 1 <= len(payload) <= 20:
        return [{"key": key, "value": store.get(key)} for key in payload]
    raise ValueError("Invalid receipt operator operation")
