from copy import deepcopy

import pytest

from core.capture_authority import verify_capture_session

PROFILE = {"id": "fixture-capture", "revision": "a" * 64}
POLICY = {"id": "fixture-podcast", "revision": "b" * 64}
SCOPES = [
    "rows:create:fixture-podcast:" + "b" * 64,
    "tables:read:podcast_episodes:id",
    "tables:patch:podcast_episodes:saved",
]
SESSION = {
    "scopes": SCOPES,
    "enrollmentProfile": PROFILE,
    "capabilities": {
        "schema": "none",
        "replica_sync": False,
        "rowCreation": {"protocol": "atomic-origin-v1", "policies": [POLICY]},
    },
}


def test_worker_accepts_exact_independent_enrollment():
    verify_capture_session(SESSION, profile=PROFILE, scopes=reversed(SCOPES), policy=POLICY)


@pytest.mark.parametrize("change", ["extra", "missing", "profile", "policy", "replica", "schema"])
def test_worker_refuses_inherited_or_changed_authority(change):
    session = deepcopy(SESSION)
    if change == "extra":
        session["scopes"].append("tables:write:podcast_episodes")
    elif change == "missing":
        session["scopes"].pop()
    elif change == "profile":
        session["enrollmentProfile"]["revision"] = "c" * 64
    elif change == "policy":
        session["capabilities"]["rowCreation"]["policies"][0]["revision"] = "d" * 64
    elif change == "replica":
        session["capabilities"]["replica_sync"] = True
    else:
        session["capabilities"]["schema"] = "full-ddl-v1"
    with pytest.raises(ValueError, match="capture worker authority"):
        verify_capture_session(session, profile=PROFILE, scopes=SCOPES, policy=POLICY)
