"""Owned media-only receipts. A single serialized worker owns store mutations."""

from copy import deepcopy
from hashlib import sha256
import hmac
import json
import re
from uuid import UUID

KINDS = {
    "movies": "movie",
    "tv-shows": "tvShow",
    "youtube-videos": "youtubeVideo",
    "articles": "article",
    "podcasts": "podcastEpisode",
}
FIELDS = frozenset({"saved", "status", "tags", "note", "consumed_at"})


class Unauthorized(ValueError):
    pass


class Conflict(ValueError):
    pass


class NotFound(KeyError):
    pass


def _uuid(value):
    try:
        return isinstance(value, str) and str(UUID(value)) == value
    except ValueError:
        return False


def _receipt(job):
    return {
        "request_id": job["request"]["request_id"],
        "state": job["state"],
        **({"item": deepcopy(job["item"])} if job["state"] == "saved" else {}),
    }


class CaptureService:
    def __init__(self, store, gateways, *, resolver=None, read_row=None):
        if not isinstance(gateways, dict):
            raise ValueError("Invalid gateway configuration")
        for name, c in gateways.items():
            if (
                not isinstance(name, str)
                or not isinstance(c, dict)
                or set(c) - {"hash", "namespace", "categories", "fields", "revoked"}
                or not isinstance(c.get("hash"), str)
                or not re.fullmatch(r"[a-f0-9]{64}", c["hash"])
                or not isinstance(c.get("namespace"), str)
                or not c["namespace"]
                or len(c["namespace"]) > 128
                or not isinstance(c.get("categories"), list)
                or not c["categories"]
                or not all(k in KINDS for k in c["categories"])
                or not isinstance(c.get("fields"), list)
                or not c["fields"]
                or not all(k in FIELDS for k in c["fields"])
                or len(set(c["fields"])) != len(c["fields"])
                or len(set(c["categories"])) != len(c["categories"])
            ):
                raise ValueError("Invalid restricted gateway configuration")
        self.store, self.gateways, self.resolver, self.read_row = (
            store,
            gateways,
            resolver,
            read_row,
        )

    def authenticate(self, authorization, envelope):
        if not isinstance(authorization, str) or not authorization.startswith("Bearer "):
            raise Unauthorized("Gateway authentication required")
        digest = sha256(authorization[7:].encode()).hexdigest()
        matches = [
            key
            for key, c in self.gateways.items()
            if not c.get("revoked") and hmac.compare_digest(c["hash"], digest)
        ]
        if len(matches) != 1 or not isinstance(envelope, dict):
            raise Unauthorized("Gateway authentication failed")
        caller = {
            "gateway": matches[0],
            "subject": envelope.get("subject"),
            "allowed_fields": envelope.get("allowed_fields"),
        }
        self._client(caller)
        return caller

    def _client(self, caller):
        c = self.gateways.get(caller.get("gateway"))
        fields = caller.get("allowed_fields")
        if (
            not c
            or c.get("revoked")
            or not isinstance(caller.get("subject"), str)
            or not re.fullmatch(r"[a-f0-9]{64}", caller["subject"])
            or not isinstance(fields, list)
            or not all(isinstance(k, str) for k in fields)
            or len(fields) != len(set(fields))
            or not set(fields).issubset(c["fields"])
        ):
            raise Unauthorized("Gateway permissions changed")
        return c

    def _key(self, caller, request_id):
        c = self._client(caller)
        if not _uuid(request_id):
            raise ValueError("Invalid capture UUID")
        # Preserve the documented namespace+subject+UUID tuple across explicit imports.
        value = json.dumps([c["namespace"], caller["subject"], request_id], separators=(",", ":"))
        return "media-capture:" + sha256(value.encode()).hexdigest()

    def submit(self, caller, request):
        self._client(caller)
        encoded = _encode_request(request, caller["allowed_fields"])
        key = self._key(caller, request.get("request_id"))
        old = self.store.get(key)
        if old:
            if old["encoded"] != encoded:
                raise Conflict("Capture identity already used")
            return _receipt(old)
        job = {
            "request": deepcopy(request),
            "encoded": encoded,
            "state": "received",
            "allowed_fields": list(caller["allowed_fields"]),
        }
        self.store[key] = job
        return _receipt(job)

    def receipt(self, caller, request_id):
        job = self.store.get(self._key(caller, request_id))
        if not job:
            raise NotFound(request_id)
        return _receipt(job)

    def process(self, caller, request_id):
        c = self._client(caller)
        key = self._key(caller, request_id)
        job = deepcopy(self.store.get(key))
        if not job:
            raise NotFound(request_id)
        if job["state"] in ("saved", "needs_review", "failed"):
            return _receipt(job)
        if not set(job["allowed_fields"]).issubset(caller["allowed_fields"]):
            job["state"] = "needs_review"
        elif job["state"] in ("processing", "uncertain") and job.get("phase") != "resolving":
            job["state"] = "uncertain"
            plan = job.get("resolution")
            if plan and self.read_row:
                try:
                    row = self.read_row(
                        plan["table"], plan["identity"], ["id", "deleted_at", *plan["values"]]
                    )
                    if row and row.get("deleted_at") is not None:
                        job["state"] = "needs_review"
                    elif (
                        row
                        and row.get("id") == plan["identity"]
                        and "deleted_at" in row
                        and all(self._same(row.get(k), v) for k, v in plan["values"].items())
                    ):
                        job["state"], job["item"] = (
                            "saved",
                            {"kind": plan["kind"], "id": plan["identity"]},
                        )
                except (ValueError, KeyError, RuntimeError, OSError):
                    pass
        else:
            job["state"], job["phase"] = "processing", "resolving"
            self.store[key] = deepcopy(job)

            def checkpoint(plan):
                job["phase"], job["resolution"] = "writing", deepcopy(plan)
                self.store[key] = deepcopy(job)

            try:
                result = self.resolver(
                    deepcopy(job["request"]),
                    list(c["categories"]),
                    list(job["allowed_fields"]),
                    checkpoint=checkpoint,
                )
                item, revision = result.get("item", {}), result.get("revision", {})
                if (
                    result.get("state") == "saved"
                    and item.get("kind") in [KINDS[k] for k in c["categories"]]
                    and item.get("id")
                    and all(revision.get(k) for k in ("updated_at", "hub_at"))
                ):
                    job["state"], job["item"] = "saved", item
                else:
                    job["state"] = (
                        "uncertain" if result.get("state") == "uncertain" else "needs_review"
                    )
            except Exception:  # noqa: BLE001 - persist uncertainty before returning, never retry writes.
                job["state"] = "uncertain"
        self.store[key] = deepcopy(job)
        return _receipt(job)

    @staticmethod
    def _same(actual, expected):
        if isinstance(expected, (dict, list)) and isinstance(actual, str):
            try:
                actual = json.loads(actual)
            except ValueError:
                return False
        return actual == expected


def _encode_request(request, allowed_fields):
    if (
        not isinstance(request, dict)
        or set(request) - {"request_id", "input", "intent", "fields"}
        or request.get("intent") not in ("save", "record_consumption")
        or not isinstance(request.get("input"), dict)
        or len(request["input"]) != 1
        or set(request["input"]) - {"text", "url"}
        or not all(isinstance(v, str) and v.strip() for v in request["input"].values())
        or not isinstance(request.get("fields", {}), dict)
        or not set(request.get("fields", {})).issubset(allowed_fields)
        or (request["intent"] == "save" and "saved" not in allowed_fields)
    ):
        raise ValueError("Invalid restricted media request")
    encoded = json.dumps(request, sort_keys=True, separators=(",", ":"), allow_nan=False)
    if len(encoded.encode()) > 65536:
        raise ValueError("Capture too large")
    return encoded


def gateway_operation(service, authorization, envelope):
    """Accept the existing delegated request format on the owning service."""
    if not isinstance(envelope, dict) or envelope.get("action") not in ("submit", "get"):
        raise ValueError("Invalid gateway request")
    submit = envelope["action"] == "submit"
    argument = "request" if submit else "request_id"
    if set(envelope) != {"action", "subject", "allowed_fields", argument}:
        raise ValueError("Invalid gateway request")
    if len(json.dumps(envelope, separators=(",", ":"), allow_nan=False).encode()) > 65536:
        raise ValueError("Capture too large")
    caller = service.authenticate(authorization, envelope)
    return envelope["action"], {"caller": caller, argument: envelope[argument]}


def gateway_request(service, authorization, envelope):
    action, operation = gateway_operation(service, authorization, envelope)
    if action == "submit":
        return service.submit(**operation)
    return service.receipt(**operation)


def restore_saved_receipts(store, records):
    """Restore verified owner exports in the serialized operator context."""
    if not isinstance(records, list) or not 1 <= len(records) <= 20:
        raise ValueError("Invalid receipt import batch")
    pending = {}
    seen = set()
    existing = 0
    for record in records:
        if not isinstance(record, dict) or set(record) != {"key", "value"}:
            raise ValueError("Invalid receipt import record")
        key, job = record["key"], record["value"]
        if (
            not isinstance(key, str)
            or not re.fullmatch(r"media-capture:[0-9a-f]{64}", key)
            or key in seen
            or not isinstance(job, dict)
            or set(job)
            != {"allowed_fields", "encoded", "item", "phase", "request", "resolution", "state"}
            or job["state"] != "saved"
            or job["phase"] != "writing"
        ):
            raise ValueError("Only completed saved history can be imported")
        seen.add(key)
        fields, item, resolution = job["allowed_fields"], job["item"], job["resolution"]
        if (
            not isinstance(fields, list)
            or not all(isinstance(field, str) and field in FIELDS for field in fields)
            or len(fields) != len(set(fields))
            or _encode_request(job["request"], fields) != job["encoded"]
            or not _uuid(job["request"].get("request_id"))
            or not isinstance(item, dict)
            or set(item) != {"kind", "id"}
            or item["kind"] not in KINDS.values()
            or not isinstance(item["id"], str)
            or not item["id"]
            or not isinstance(resolution, dict)
            or set(resolution) != {"table", "identity", "kind", "values"}
            or resolution["identity"] != item["id"]
            or resolution["kind"] != item["kind"]
            or not isinstance(resolution["table"], str)
            or not re.fullmatch(r"[A-Za-z][A-Za-z0-9_]*", resolution["table"])
            or not isinstance(resolution["values"], dict)
        ):
            raise ValueError("Invalid saved receipt evidence")
        before = store.get(key)
        if before is None:
            pending[key] = deepcopy(job)
        elif before != job:
            raise Conflict("Saved receipt import conflict")
        else:
            existing += 1
    for key, job in pending.items():
        store[key] = job
    return {"imported": len(pending), "existing": existing}


def gateway_http_response(service, authorization, raw_body):
    """Return the status and receipt expected by the existing Soma adapter."""
    if not isinstance(raw_body, bytes) or len(raw_body) > 65536:
        return 400, {"error": "invalid capture"}
    return gateway_result(
        lambda: gateway_request(service, authorization, json.loads(raw_body.decode("utf-8")))
    )


def gateway_result(run):
    try:
        return 200, run()
    except Unauthorized:
        return 401, {"error": "unauthorized"}
    except NotFound:
        return 404, {"error": "capture not found"}
    except Conflict:
        return 409, {"error": "request conflict"}
    except ValueError:
        return 400, {"error": "invalid capture"}
