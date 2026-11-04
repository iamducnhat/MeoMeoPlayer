#!/usr/bin/env python3
"""Check design data, cross-references and the JSON-Schema subset used by examples.

This is a documentation validator, not an emulator acceptance test or a complete
Draft 2020-12 implementation. It does not contact or modify any Android guest.
"""
from collections import Counter
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
import json
import re
import uuid

BASE = Path(__file__).resolve().parent


def read(path):
    return json.loads(path.read_text())


def same_json(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return type(a) is type(b) and a == b
    return a == b


def check_contract_subset(schema, value, root=None, path="$", errors=None):
    """Evaluate only the explicitly listed schema keywords generated here."""
    if root is None:
        root = schema
    if errors is None:
        errors = []
    if "$ref" in schema:
        pointer = schema["$ref"]
        assert pointer.startswith("#/"), pointer
        target = root
        for part in pointer[2:].split("/"):
            target = target[part.replace("~1", "/").replace("~0", "~")]
        return check_contract_subset(target, value, root, path, errors)
    if "anyOf" in schema:
        alternatives = [check_contract_subset(s, value, root, path, []) for s in schema["anyOf"]]
        if all(alternatives):
            errors.append(f"{path}: no anyOf alternative matched ({alternatives})")
        return errors
    if "const" in schema and not same_json(value, schema["const"]):
        errors.append(f"{path}: const mismatch")
    if "enum" in schema and not any(same_json(value, v) for v in schema["enum"]):
        errors.append(f"{path}: value outside enum")
    type_name = schema.get("type")
    matches = {
        "object": isinstance(value, dict), "array": isinstance(value, list),
        "string": isinstance(value, str), "boolean": type(value) is bool,
        "integer": type(value) is int, "number": type(value) in (int, float),
        "null": value is None,
    }
    if type_name and not matches.get(type_name, False):
        errors.append(f"{path}: expected {type_name}, received {type(value).__name__}")
        return errors
    if isinstance(value, dict):
        properties = schema.get("properties", {})
        for key in schema.get("required", []):
            if key not in value:
                errors.append(f"{path}.{key}: required")
        for key, item in value.items():
            if key in properties:
                check_contract_subset(properties[key], item, root, f"{path}.{key}", errors)
            elif schema.get("additionalProperties") is False:
                errors.append(f"{path}.{key}: additional property")
    if isinstance(value, list):
        if "minItems" in schema and len(value) < schema["minItems"]:
            errors.append(f"{path}: too few items")
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            errors.append(f"{path}: too many items")
        if "items" in schema:
            for i, item in enumerate(value):
                check_contract_subset(schema["items"], item, root, f"{path}[{i}]", errors)
    if isinstance(value, str):
        if "pattern" in schema and not re.search(schema["pattern"], value):
            errors.append(f"{path}: pattern mismatch")
        if "minLength" in schema and len(value) < schema["minLength"]:
            errors.append(f"{path}: string too short")
        if schema.get("format") == "uuid":
            try:
                uuid.UUID(value)
            except ValueError:
                errors.append(f"{path}: invalid UUID")
    if type(value) in (int, float):
        if "minimum" in schema and value < schema["minimum"]:
            errors.append(f"{path}: below minimum")
        if "maximum" in schema and value > schema["maximum"]:
            errors.append(f"{path}: above maximum")
    return errors


class DocumentLinks(HTMLParser):
    def __init__(self):
        super().__init__()
        self.ids = []
        self.links = []

    def handle_starttag(self, tag, attrs):
        attributes = dict(attrs)
        if "id" in attributes:
            self.ids.append(attributes["id"])
        if tag == "a" and "href" in attributes:
            self.links.append(attributes["href"])


def main():
    common = read(BASE / "common-contracts.json")
    wanted = {s["id"] for s in common["structure_index"]}
    records = {r["name"] for r in common["shared_records"]}
    structures = []
    for name in ("runtime", "identity", "peripherals", "memory", "services", "game"):
        part = read(BASE / f"parts/{name}.json")
        source_ids = {s["id"] for s in part["sources"]}
        for structure in part["structures"]:
            assert set(structure["source_ids"]) <= source_ids, (name, structure["id"], "source refs")
            assert set(structure["depends_on"]) <= wanted, (name, "dependency refs")
            for record in structure["records"]:
                assert record["name"] not in records, (name, "canonical record redefinition", record["name"])
            structures.append(structure)
    assert {s["id"] for s in structures} == wanted
    assert len(structures) == len(wanted) == 24
    all_record_names = records | {r["name"] for s in structures for r in s["records"]}
    unresolved_records = []
    for structure in structures:
        refs = []
        for key in ("record_refs", "shared_record_refs", "canonical_record_refs"):
            refs.extend(structure.get(key, []))
        for raw in refs:
            name = raw.get("name", raw.get("ref", "")) if isinstance(raw, dict) else raw
            name = name.rsplit(".", 1)[-1]
            if name not in all_record_names:
                unresolved_records.append((structure["id"], name))
    assert not unresolved_records, unresolved_records

    catalog = read(BASE.parent / "research/lienquan-settings-catalog.json")
    settings = {s["id"]: (g["id"], s) for g in catalog["groups"] for s in g["settings"]}
    bindings = read(BASE / "parts/settings-bindings.json")["bindings"]
    assert len(bindings) == len(settings)
    assert Counter(b["setting_id"] for b in bindings) == Counter({key: 1 for key in settings})
    for binding in bindings:
        assert binding["primary_structure_id"] in wanted
        assert set(binding.get("secondary_structure_ids", [])) <= wanted
        group, setting = settings[binding["setting_id"]]
        prefix = "telemetry" if setting["control_class"] == "read_only_status" else "configuration"
        assert binding["config_path"] == f"{prefix}.{group}.{setting['id']}", binding

    instance_schema = read(BASE / "contracts/instance-spec.schema.json")
    example = read(BASE / "examples/lienquan-m3pro.draft.json")
    schema_errors = check_contract_subset(instance_schema, example)
    assert not schema_errors, schema_errors
    assert example["requirements"]["root_required"] is True
    assert example["requirements"]["same_guest_and_live_session_required"] is True
    assert not any(key.startswith("telemetry") for key in example)

    html = DocumentLinks()
    html.feed((BASE / "index.html").read_text())
    ids = set(html.ids)
    duplicate_ids = [k for k, v in Counter(html.ids).items() if v > 1]
    assert not duplicate_ids, duplicate_ids
    bad_links = []
    for href in html.links:
        parts = urlsplit(href)
        if parts.scheme or parts.netloc:
            continue
        if not parts.path:
            if parts.fragment and unquote(parts.fragment) not in ids:
                bad_links.append(href)
        else:
            path = Path(unquote(parts.path))
            if not path.is_absolute():
                path = BASE / path
            if not path.is_file():
                bad_links.append(href)
    assert not bad_links, bad_links

    json_files = list(BASE.rglob("*.json"))
    for path in json_files:
        read(path)
    output = {
        "status": "passed", "design_only": True, "runtime_actions": 0,
        "structures": len(structures), "settings": len(settings),
        "bindings": len(bindings), "json_files": len(json_files),
        "schema_example": "passed supported subset", "html_links": len(html.links),
        "unresolved_record_refs": unresolved_records, "broken_local_links": bad_links,
        "validator_scope": "Documentation syntax, structure/source/record/setting references, example scalar/object/enum/range contract subset and local HTML anchors. No emulator, hardware, game, performance or full JSON-Schema conformance validation."
    }
    (BASE / "validation-report.json").write_text(json.dumps(output, ensure_ascii=False, indent=2) + "\n")
    print(json.dumps(output, ensure_ascii=False))


if __name__ == "__main__":
    main()
