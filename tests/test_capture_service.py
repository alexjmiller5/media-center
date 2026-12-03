"""Restricted service receipts preserve request identity and uncertain outcomes."""

from copy import deepcopy
from hashlib import sha256

import pytest

from core.capture_service import CaptureService, Conflict, Unauthorized, NotFound

RID = "11111111-1111-4111-8111-111111111111"
REQUEST = {"request_id": RID, "input": {"text": "save a synthetic movie"}, "intent": "save"}
CONFIG = {
    "gateway": {
        "hash": sha256(b"fixture-secret").hexdigest(),
        "namespace": "legacy-gateway",
        "categories": ["movies"],
        "fields": ["saved", "status"],
    }
}


def fixture(resolver=None, read=None):
    store = {}
    service = CaptureService(store, deepcopy(CONFIG), resolver=resolver, read_row=read)
    caller = service.authenticate(
        "Bearer fixture-secret", {"subject": "a" * 64, "allowed_fields": ["saved", "status"]}
    )
    return store, service, caller


def test_accept_duplicate_and_saved_receipt_are_exact_and_never_replay():
    calls = []

    def resolve(request, categories, fields, checkpoint):
        calls.append(request)
        assert categories == ["movies"] and fields == ["saved", "status"]
        checkpoint(
            {"table": "movies", "identity": "fixture-film", "values": {"saved": 1}, "kind": "movie"}
        )
        return {
            "state": "saved",
            "item": {"kind": "movie", "id": "fixture-film"},
            "revision": {"updated_at": "r", "hub_at": "r"},
        }

    store, service, caller = fixture(resolve)
    assert service.submit(caller, REQUEST) == {"request_id": RID, "state": "received"}
    assert service.submit(caller, REQUEST)["state"] == "received"
    result = service.process(caller, RID)
    assert result == {
        "request_id": RID,
        "state": "saved",
        "item": {"kind": "movie", "id": "fixture-film"},
    }
    assert service.process(caller, RID) == service.receipt(caller, RID) == result
    assert len(calls) == 1
    with pytest.raises(Conflict):
        service.submit(caller, {**REQUEST, "intent": "record_consumption"})
    assert len(store) == 1


def test_gateway_subject_permissions_and_revocation_cannot_escape():
    store, service, caller = fixture()
    service.submit(caller, REQUEST)
    with pytest.raises(Unauthorized):
        service.authenticate("Bearer wrong", {"subject": "a" * 64, "allowed_fields": ["saved"]})
    with pytest.raises(Unauthorized):
        service.authenticate(
            "Bearer fixture-secret", {"subject": "a" * 64, "allowed_fields": ["note"]}
        )
    with pytest.raises(NotFound):
        service.receipt({**caller, "subject": "b" * 64}, RID)
    service.gateways["gateway"]["revoked"] = True
    with pytest.raises(Unauthorized):
        service.process(caller, RID)
    with pytest.raises(Unauthorized):
        service.receipt(caller, RID)


def test_uncertain_primary_write_only_reconciles_full_values_never_replays():
    calls = []

    def interrupted(request, categories, fields, checkpoint):
        calls.append(True)
        checkpoint(
            {
                "table": "movies",
                "identity": "fixture-film",
                "values": {"saved": 1, "status": "Finished"},
                "kind": "movie",
            }
        )
        raise SystemExit("interrupted after write")

    store, service, caller = fixture(
        interrupted,
        lambda table, identity, columns: {
            "id": identity,
            "deleted_at": None,
            "saved": 1,
            "status": "Not Started",
        },
    )
    service.submit(caller, REQUEST)
    with pytest.raises(SystemExit):
        service.process(caller, RID)
    assert service.process(caller, RID)["state"] == "uncertain"
    service.read_row = lambda table, identity, columns: {
        "id": identity,
        "deleted_at": None,
        "saved": 1,
        "status": "Finished",
    }
    assert service.process(caller, RID)["state"] == "saved"
    assert len(calls) == 1


def test_general_categories_and_forged_fields_are_denied_before_resolver():
    for changes in [{"categories": ["tasks"]}, {"fields": ["raw_source"]}]:
        cfg = deepcopy(CONFIG)
        cfg["gateway"].update(changes)
        with pytest.raises(ValueError):
            CaptureService({}, cfg)
    _, service, caller = fixture(lambda *args: pytest.fail("must not resolve"))
    with pytest.raises(ValueError):
        service.submit(caller, {**REQUEST, "fields": {"note": "ungranted"}})
    with pytest.raises(ValueError):
        service.submit(caller, {**REQUEST, "workspace": "other"})


def test_permissions_removed_after_queue_prevent_resolution_and_unproved_success_is_reviewed():
    _, service, caller = fixture(lambda *args, **kwargs: pytest.fail("must not resolve"))
    service.submit(caller, REQUEST)
    service.gateways["gateway"]["fields"] = ["status"]
    narrowed = {**caller, "allowed_fields": ["status"]}
    assert service.process(narrowed, RID)["state"] == "needs_review"
    _, service, caller = fixture(
        lambda *args, **kwargs: {"state": "saved", "item": {"kind": "movie", "id": "fiction"}}
    )
    service.submit(caller, REQUEST)
    assert service.process(caller, RID)["state"] == "needs_review"


def test_gateway_accepts_only_soma_envelope_and_keeps_receipt_key_across_rotation():
    from core.capture_service import gateway_request

    store, service, caller = fixture()
    auth = "Bearer fixture-secret"
    payload = {
        "action": "submit",
        "subject": caller["subject"],
        "allowed_fields": caller["allowed_fields"],
        "request": REQUEST,
    }
    assert gateway_request(service, auth, payload) == {"request_id": RID, "state": "received"}
    with pytest.raises(ValueError):
        gateway_request(service, auth, {**payload, "workspace": "untrusted"})
    with pytest.raises(ValueError):
        gateway_request(
            service,
            auth,
            {
                **payload,
                "request": {
                    **REQUEST,
                    "input": {"text": "x" * 65536},
                },
            },
        )
    assert len(store) == 1
    config = deepcopy(CONFIG)
    config["gateway"]["hash"] = sha256(b"replacement-secret").hexdigest()
    replacement = CaptureService(store, config)
    read = {
        "action": "get",
        "subject": caller["subject"],
        "allowed_fields": caller["allowed_fields"],
        "request_id": RID,
    }
    with pytest.raises(Unauthorized):
        gateway_request(replacement, auth, read)
    assert gateway_request(replacement, "Bearer replacement-secret", read) == {
        "request_id": RID,
        "state": "received",
    }
    with pytest.raises(NotFound):
        gateway_request(replacement, "Bearer replacement-secret", {**read, "subject": "b" * 64})


def test_saved_history_import_preserves_legacy_receipt_and_rejects_conflicts_without_replay():
    from core.capture_service import restore_saved_receipts

    store, service, caller = fixture(lambda *a, **k: pytest.fail("must not replay"))
    namespace = CONFIG["gateway"]["namespace"]
    from hashlib import sha256
    import json

    key = (
        "media-capture:"
        + sha256(
            json.dumps([namespace, caller["subject"], RID], separators=(",", ":")).encode()
        ).hexdigest()
    )
    job = {
        "request": REQUEST,
        "encoded": json.dumps(REQUEST, sort_keys=True, separators=(",", ":")),
        "allowed_fields": ["saved", "status"],
        "phase": "writing",
        "state": "saved",
        "item": {"kind": "movie", "id": "film"},
        "resolution": {
            "table": "movies",
            "identity": "film",
            "kind": "movie",
            "values": {"saved": 1},
        },
    }
    record = {"key": key, "value": job}
    assert restore_saved_receipts(store, [record]) == {"imported": 1, "existing": 0}
    assert restore_saved_receipts(store, [record]) == {"imported": 0, "existing": 1}
    assert service.process(caller, RID) == {
        "request_id": RID,
        "state": "saved",
        "item": job["item"],
    }
    with pytest.raises(ValueError):
        restore_saved_receipts(store, [{**record, "value": {**job, "state": "processing"}}])
    with pytest.raises(Conflict):
        restore_saved_receipts(
            store,
            [
                {
                    **record,
                    "value": {
                        **job,
                        "item": {"kind": "movie", "id": "other"},
                        "resolution": {**job["resolution"], "identity": "other"},
                    },
                }
            ],
        )
    assert store == {key: job}


def test_gateway_http_adapter_matches_soma_error_and_receipt_contract():
    import json

    from core.capture_service import gateway_http_response

    store, service, caller = fixture()
    credentials = "Bearer fixture-secret"
    base = {"subject": caller["subject"], "allowed_fields": caller["allowed_fields"]}

    def send(body, token=credentials):
        return gateway_http_response(service, token, json.dumps(body).encode())

    read = {**base, "action": "get", "request_id": RID}
    assert send(read)[0] == 404
    assert send(read, "Bearer incorrect")[0] == 401
    assert send({**read, "workspace": "invalid"})[0] == 400
    assert gateway_http_response(service, credentials, b"x" * 65537)[0] == 400
    assert not store
    submit = {**base, "action": "submit", "request": REQUEST}
    assert send(submit) == (200, {"request_id": RID, "state": "received"})
    assert send({**submit, "request": {**REQUEST, "intent": "record_consumption"}})[0] == 409
    assert send(read) == (200, {"request_id": RID, "state": "received"})
    assert len(store) == 1
