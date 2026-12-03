import json
from pathlib import Path

import pytest

from core.capture_store import CaptureStore


KEY = "media-capture:" + "a" * 64


def test_capture_checkpoint_survives_reopen_and_commits_each_transition(tmp_path):
    observed = []

    def commit():
        (path,) = tmp_path.glob("*.json")
        observed.append(json.loads(path.read_text())["state"])

    store = CaptureStore(tmp_path, commit)
    store[KEY] = {"state": "received"}
    store[KEY] = {"state": "processing", "phase": "writing"}
    assert CaptureStore(tmp_path, commit)[KEY] == {"state": "processing", "phase": "writing"}
    assert observed == ["received", "processing"]
    assert (next(tmp_path.glob("*.json")).stat().st_mode & 0o777) == 0o600


def test_storage_refuses_invalid_key_and_keeps_previous_checkpoint_on_failure(
    tmp_path, monkeypatch
):
    store = CaptureStore(tmp_path, lambda: None)
    store[KEY] = {"state": "received"}
    with pytest.raises(ValueError):
        store["media-capture:../other"] = {"state": "saved"}

    def fail_replace(*args):
        raise OSError("simulated interrupted write")

    monkeypatch.setattr(Path, "replace", fail_replace)
    with pytest.raises(OSError):
        store[KEY] = {"state": "saved"}
    assert store[KEY] == {"state": "received"}
    assert len(list(tmp_path.iterdir())) == 1
