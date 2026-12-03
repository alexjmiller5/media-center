"""Insert-only creation and revision-guarded media edits, without mutation retries."""

import json

import httpx

from core.hub import now_iso


def same_value(actual, expected):
    if isinstance(expected, (list, dict)) and isinstance(actual, str):
        try:
            actual = json.loads(actual)
        except ValueError:
            return False
    return actual == expected


def save_media(hub, binding, identity, initializer, requested_values, *, checkpoint=None):
    reserved = {"id", "created_at", "updated_at", "hub_at", "deleted_at"}

    def result(state, **extra):
        return {"state": state, "identity": identity, **extra}

    if (
        not isinstance(identity, str)
        or not identity.strip()
        or reserved.intersection(requested_values)
        or not set(requested_values).issubset(binding["editable_columns"])
    ):
        return result("needs_review", reason="field_or_identity_not_permitted")
    table = binding["table"]
    if checkpoint:
        checkpoint({"table": table, "identity": identity, "values": requested_values})
    columns = sorted({*requested_values, "id", "updated_at", "hub_at", "deleted_at"})
    try:
        row = hub.read_row(table, identity, columns)
        if row is None:
            new = {k: v for k, v in initializer.items() if k not in reserved}
            new.update(requested_values)
            if binding.get("create_only"):
                policy = binding.get("create_policy")
                if not policy or new.get("url") != identity:
                    return result("needs_review", reason="creation_policy_required")
                values = {
                    key: json.dumps(value, ensure_ascii=False, separators=(",", ":"))
                    if isinstance(value, (list, dict))
                    else value
                    for key, value in new.items()
                }
                receipt = hub.post(
                    "/v1/rows/create",
                    {
                        "policy": policy,
                        "sourceId": identity,
                        "target": {"kind": "generated", "id": identity},
                        "updatedAt": now_iso(),
                        "values": values,
                    },
                )
                if (
                    receipt.get("id") != identity
                    or receipt.get("policy") != policy
                    or receipt.get("kind") not in ("created", "existing")
                ):
                    return result("uncertain", reason="invalid_creation_receipt")
            else:
                new.update(id=identity, updated_at=now_iso())
                receipt = hub.insert(table, [new])
                if receipt.get("rejected"):
                    return result("needs_review", reason="insert_rejected")
            row = hub.read_row(table, identity, columns)
            if row is None:
                return result("uncertain", reason="insert_not_observed")
        if row["deleted_at"] is not None:
            return result("needs_review", reason="record_deleted")
        revision = {k: row.get(k) for k in ("updated_at", "hub_at")}
        if not all(isinstance(v, str) and v for v in revision.values()):
            return result("needs_review", reason="revision_required")
        values = {k: v for k, v in requested_values.items() if not same_value(row.get(k), v)}
        if not values:
            return result("saved", revision=revision)
        receipt = hub.patch(table, identity, values, revision)
        current = receipt["revision"]
        if receipt.get("id") != identity or not all(
            isinstance(current.get(k), str) and current[k] for k in ("updated_at", "hub_at")
        ):
            return result("uncertain", reason="invalid_patch_receipt")
        return result("saved", revision=current)
    except httpx.HTTPStatusError as error:
        if error.response.status_code == 409:
            return result("conflict", reason="revision_conflict")
        if error.response.status_code in (400, 401, 403, 404, 422):
            return result("needs_review", reason="request_rejected")
        return result("uncertain", reason="service_unavailable")
    except (httpx.RequestError, ValueError, KeyError, RuntimeError):
        return result("uncertain", reason="reply_unavailable")
