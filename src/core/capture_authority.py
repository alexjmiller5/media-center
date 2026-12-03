"""Fail closed unless the worker has its exact approved Soma authority."""

import re


def verify_capture_session(session, *, profile, scopes, policy):
    expected = sorted(scopes)
    creation = f"rows:create:{policy['id']}:{policy['revision']}"
    narrowed = re.compile(r"tables:(?:read|patch):[A-Za-z_][A-Za-z0-9_]*:[A-Za-z_][A-Za-z0-9_]*")
    if (
        not expected
        or len(expected) != len(set(expected))
        or creation not in expected
        or any(scope != creation and not narrowed.fullmatch(scope) for scope in expected)
    ):
        raise ValueError("Invalid configured capture worker authority")
    if not isinstance(session, dict):
        raise ValueError("Invalid capture worker authority")
    received = session.get("scopes")
    caps = session.get("capabilities")
    if (
        not isinstance(received, list)
        or not all(isinstance(scope, str) for scope in received)
        or sorted(received) != expected
        or session.get("enrollmentProfile") != profile
        or not isinstance(caps, dict)
        or caps.get("schema") != "none"
        or caps.get("replica_sync") is not False
        or caps.get("rowCreation") != {"protocol": "atomic-origin-v1", "policies": [policy]}
    ):
        raise ValueError("Unexpected capture worker authority")
