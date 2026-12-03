"""Translate a restricted capture into one checked media write."""

from core.capture_service import FIELDS, KINDS
from core.capture_write import save_media


def _valid_field(field, value):
    if value is None:
        return True
    if field == "tags":
        return isinstance(value, list) and all(isinstance(tag, str) for tag in value)
    return isinstance(value, str)


class CaptureResolver:
    def __init__(self, hub, bindings, interpret, identify):
        self.hub = hub
        self.bindings = bindings
        self.interpret = interpret
        self.identify = identify

    def __call__(self, request, categories, fields, *, checkpoint):
        source = request["input"]
        interpretation = self.interpret(source)
        category = interpretation.get("category")
        if category not in KINDS or category not in categories or category not in self.bindings:
            return {"state": "needs_review", "reason": "unsupported_category"}
        binding = self.bindings[category]
        mapping = binding["fields"]
        inferred = interpretation.get("fields", {})
        explicit = request.get("fields", {})
        if not isinstance(inferred, dict):
            return {"state": "needs_review", "reason": "invalid_interpretation"}
        # Preserve explicit clear values. An inferred omission or null never clears a field.
        logical = {key: value for key, value in inferred.items() if value is not None}
        logical.update(explicit)
        if any(
            field == "saved"
            or field not in FIELDS
            or field not in fields
            or field not in mapping
            or not _valid_field(field, value)
            for field, value in logical.items()
        ):
            return {"state": "needs_review", "reason": "field_not_editable"}
        requested = {mapping[field]: value for field, value in logical.items()}
        if request["intent"] == "save":
            if "saved" not in fields or "saved" not in mapping:
                return {"state": "needs_review", "reason": "field_not_editable"}
            requested[mapping["saved"]] = 1
        if binding.get("confirm", False):
            return {"state": "needs_review", "reason": "confirmation_required"}
        # An explicit URL is an identity input. A model cannot substitute another URL.
        identity_input = (
            source.get("url") or interpretation.get("url") or interpretation.get("title")
        )
        if not isinstance(identity_input, str) or not identity_input.strip():
            return {"state": "needs_review", "reason": "identity_required"}
        identifier = self.identify.get(category)
        if identifier is None or (identified := identifier(identity_input)) is None:
            return {"state": "needs_review", "reason": "identity_unresolved"}
        identity, initializer = identified
        kind = KINDS[category]
        result = save_media(
            self.hub,
            {**binding, "editable_columns": mapping.values()},
            identity,
            initializer,
            requested,
            checkpoint=lambda plan: checkpoint({**plan, "kind": kind}),
        )
        if result["state"] == "saved":
            result["item"] = {"kind": kind, "id": identity}
        return result
