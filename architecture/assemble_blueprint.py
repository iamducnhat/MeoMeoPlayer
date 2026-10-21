#!/usr/bin/env python3
"""Assemble the architecture parts into one reviewable blueprint.

The assembler deliberately has no repository-specific runtime dependency.  It
loads the already-authored contracts and parts, validates their cross-links,
normalises source and record references, and only then writes the JSON, HTML
and Mermaid views.  It never manufactures a missing input part.

Run it from any working directory, for example:

    python3 /absolute/path/to/architecture/assemble_blueprint.py

Use ``--check-only`` while parts are still being authored.  A failed check
does not write output files.
"""

from __future__ import annotations

import argparse
import copy
import datetime as _datetime
import html
import json
import os
import re
import sys
import tempfile
from collections import Counter, defaultdict
from pathlib import Path
from typing import Any, Iterable, Mapping


REQUIRED_PARTS = (
    "runtime",
    "identity",
    "peripherals",
    "memory",
    "services",
    "game",
)
STRUCTURE_IDS = tuple(f"S{i:02d}" for i in range(1, 25))
SETTING_ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_]*$")
PATH_RE = re.compile(r"^(configuration|telemetry)\.([A-Za-z][A-Za-z0-9_]*)\.([A-Za-z][A-Za-z0-9_]*)$")
HTTP_SCHEMES = ("http://", "https://", "mailto:")


class AssemblyError(RuntimeError):
    """Input or cross-reference validation failed."""


def fail(message: str) -> "NoReturn":
    raise AssemblyError(message)


def as_list(value: Any, label: str) -> list[Any]:
    if not isinstance(value, list):
        fail(f"{label} must be a JSON array")
    return value


def as_dict(value: Any, label: str) -> dict[str, Any]:
    if not isinstance(value, dict):
        fail(f"{label} must be a JSON object")
    return value


def load_json(path: Path) -> dict[str, Any]:
    if not path.is_file():
        fail(f"required input is missing: {path}")
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as exc:
        fail(f"invalid JSON in {path}: {exc}")
    return as_dict(value, str(path))


def deep_copy(value: Any) -> Any:
    return copy.deepcopy(value)


def slug(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]+", "_", value).strip("_") or "source"


def is_external_url(value: Any) -> bool:
    return isinstance(value, str) and value.startswith(HTTP_SCHEMES)


def rel_posix(path: Path, start: Path) -> str:
    return Path(os.path.relpath(str(path), str(start))).as_posix()


def json_text(value: Any, *, compact: bool = False) -> str:
    return json.dumps(
        value,
        ensure_ascii=False,
        sort_keys=not compact,
        indent=None if compact else 2,
        separators=(",", ":") if compact else None,
    )


def field_signature(field: Mapping[str, Any]) -> dict[str, Any]:
    """Compare fields while allowing common records to use meaning_vi."""

    return {
        "name": field.get("name"),
        "type": field.get("type"),
        "origin": field.get("origin"),
        "mutability": field.get("mutability"),
        "description": field.get("constraints_vi", field.get("meaning_vi")),
    }


def record_conflicts(canonical: Mapping[str, Any], duplicate: Mapping[str, Any]) -> list[str]:
    conflicts: list[str] = []
    c_fields = {f.get("name"): field_signature(f) for f in canonical.get("fields", [])}
    d_fields = {f.get("name"): field_signature(f) for f in duplicate.get("fields", [])}
    if set(c_fields) != set(d_fields):
        conflicts.append(
            "field names differ: canonical=%s duplicate=%s"
            % (sorted(str(x) for x in c_fields), sorted(str(x) for x in d_fields))
        )
    for name in sorted(set(c_fields) & set(d_fields), key=str):
        left = c_fields[name]
        right = d_fields[name]
        for key in ("type", "origin", "mutability", "description"):
            if left.get(key) != right.get(key):
                conflicts.append(f"{name}.{key} differs")
    return conflicts


def resolve_local_path(root: Path, origin_file: Path, raw: str) -> Path:
    candidate = Path(raw).expanduser()
    if candidate.is_absolute():
        return candidate.resolve()
    root_candidate = (root / candidate).resolve()
    if root_candidate.exists():
        return root_candidate
    origin_candidate = (origin_file.parent / candidate).resolve()
    return origin_candidate


def normalize_source(
    *,
    root: Path,
    output_dir: Path,
    origin_file: Path,
    origin_namespace: str,
    source: Mapping[str, Any],
) -> dict[str, Any]:
    source_id = source.get("id")
    if not isinstance(source_id, str) or not source_id:
        fail(f"source in {origin_file} has no non-empty string id")
    title = source.get("title", source.get("name", source_id))
    if not isinstance(title, str) or not title:
        fail(f"source {source_id!r} in {origin_file} has no title")

    raw_url = source.get("url")
    raw_path = source.get("path")
    raw_location = raw_path if isinstance(raw_path, str) and raw_path else raw_url
    source_kind = source.get("kind")
    if not isinstance(source_kind, str) or not source_kind:
        source_kind = "external_url" if is_external_url(raw_location) else "local_file"

    normalized: dict[str, Any] = {
        "id": f"{slug(origin_namespace)}__{slug(source_id)}",
        "original_id": source_id,
        "namespace": origin_namespace,
        "origin_file": rel_posix(origin_file, root),
        "title": title,
        "kind": source_kind,
    }
    for key in ("used_for_vi", "description", "publisher", "date"):
        if key in source:
            normalized[key] = deep_copy(source[key])

    if raw_location is None:
        if source_kind.startswith("local") or source_id.startswith("local"):
            fail(f"local source {source_id!r} in {origin_file} has no url/path")
        normalized.update({"url": None, "path": None, "local_exists": None})
        normalized["original_url"] = raw_url
        return normalized

    if is_external_url(raw_location):
        normalized.update(
            {
                "url": raw_location,
                "path": None,
                "local_exists": None,
                "original_url": raw_url,
            }
        )
        if raw_path:
            normalized["original_path"] = raw_path
        return normalized

    local_path = resolve_local_path(root, origin_file, str(raw_location))
    if not local_path.exists():
        fail(
            f"local source {source_id!r} in {origin_file} points to missing file: "
            f"{raw_location} (resolved {local_path})"
        )
    try:
        root_relative = rel_posix(local_path, root)
    except ValueError:
        root_relative = str(local_path)
    output_relative = rel_posix(local_path, output_dir)
    normalized.update(
        {
            "url": output_relative,
            "path": root_relative,
            "local_exists": True,
            "original_url": raw_url,
        }
    )
    if raw_path:
        normalized["original_path"] = raw_path
    return normalized


def source_objects(data: Mapping[str, Any], *, common: bool = False) -> list[dict[str, Any]]:
    value = data.get("primary_sources" if common else "sources", [])
    if value is None:
        return []
    if isinstance(value, list):
        return [as_dict(item, "source entry") for item in value]
    if isinstance(value, dict):
        result: list[dict[str, Any]] = []
        for key, item in value.items():
            record = as_dict(item, f"source {key}")
            record = deep_copy(record)
            record.setdefault("id", key)
            result.append(record)
        return result
    fail("sources/primary_sources must be an array or object")


def validate_common(common: Mapping[str, Any]) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]]]:
    index = as_list(common.get("structure_index"), "common.structure_index")
    ids = []
    index_by_id: dict[str, dict[str, Any]] = {}
    for item in index:
        record = as_dict(item, "common.structure_index entry")
        sid = record.get("id")
        if not isinstance(sid, str):
            fail("common.structure_index contains an entry without string id")
        ids.append(sid)
        if sid in index_by_id:
            fail(f"duplicate structure id in common.structure_index: {sid}")
        index_by_id[sid] = record
    if tuple(ids) != STRUCTURE_IDS:
        fail(
            "common.structure_index must contain exactly S01..S24 in order; "
            f"got {ids!r}"
        )
    for sid, item in index_by_id.items():
        for key in ("key", "name_vi"):
            if not isinstance(item.get(key), str) or not item[key]:
                fail(f"common.structure_index {sid} missing {key}")
    shared = as_list(common.get("shared_records", []), "common.shared_records")
    shared_by_name: dict[str, dict[str, Any]] = {}
    for item in shared:
        record = as_dict(item, "common.shared_records entry")
        name = record.get("name")
        owner = record.get("owner_structure_id")
        if not isinstance(name, str) or not name:
            fail("common shared record has no name")
        if name in shared_by_name:
            fail(f"duplicate common shared record: {name}")
        if owner not in STRUCTURE_IDS:
            fail(f"common shared record {name} has invalid owner {owner!r}")
        fields = as_list(record.get("fields", []), f"common shared record {name}.fields")
        field_names = [as_dict(f, f"common shared record {name}.field").get("name") for f in fields]
        if any(not isinstance(field_name, str) or not field_name for field_name in field_names):
            fail(f"common shared record {name} has a field without a name")
        if len(field_names) != len(set(field_names)):
            fail(f"common shared record {name} has duplicate fields")
        shared_by_name[name] = record
    return index, shared_by_name


def validate_structure_shape(structure: Mapping[str, Any], source_label: str) -> None:
    sid = structure.get("id")
    required = (
        "id",
        "key",
        "name_vi",
        "purpose_vi",
        "status",
        "modules",
        "records",
        "interfaces",
        "flows",
        "persistence",
        "depends_on",
        "failure_modes_vi",
        "acceptance_vi",
        "unknowns_vi",
        "source_ids",
    )
    for key in required:
        if key not in structure:
            fail(f"{source_label} structure {sid!r} missing required field {key}")
    if not isinstance(sid, str) or sid not in STRUCTURE_IDS:
        fail(f"{source_label} has invalid structure id {sid!r}")
    for key in ("modules", "records", "interfaces", "flows", "persistence", "depends_on", "source_ids"):
        if not isinstance(structure.get(key), list):
            fail(f"{source_label} {sid}.{key} must be an array")
    module_names = set()
    for module in structure["modules"]:
        item = as_dict(module, f"{source_label} {sid}.modules entry")
        for key in ("name", "side", "proposed_path", "responsibility_vi"):
            if not isinstance(item.get(key), str) or not item[key]:
                fail(f"{source_label} {sid}.modules entry missing {key}")
        if item["name"] in module_names:
            fail(f"{source_label} {sid} has duplicate module {item['name']}")
        module_names.add(item["name"])
    record_names = set()
    for record in structure["records"]:
        item = as_dict(record, f"{source_label} {sid}.records entry")
        name = item.get("name")
        if not isinstance(name, str) or not name:
            fail(f"{source_label} {sid} has record without name")
        if name in record_names:
            fail(f"{source_label} {sid} has duplicate record {name}")
        record_names.add(name)
        fields = as_list(item.get("fields", []), f"{source_label} {sid}.{name}.fields")
        field_names = []
        for field in fields:
            f = as_dict(field, f"{source_label} {sid}.{name}.field")
            for key in ("name", "type", "origin", "mutability"):
                if not isinstance(f.get(key), str) or not f[key]:
                    fail(f"{source_label} {sid}.{name} field missing {key}")
            field_names.append(f["name"])
        if len(field_names) != len(set(field_names)):
            fail(f"{source_label} {sid}.{name} has duplicate fields")
    for dependency in structure["depends_on"]:
        if dependency not in STRUCTURE_IDS:
            fail(f"{source_label} {sid} has invalid depends_on reference {dependency!r}")
    if len(structure["source_ids"]) != len(set(structure["source_ids"])):
        fail(f"{source_label} {sid} has duplicate source_ids")
    for source_id in structure["source_ids"]:
        if not isinstance(source_id, str) or not source_id:
            fail(f"{source_label} {sid} has non-string source_id")


def ref_name(raw: Any) -> str:
    if isinstance(raw, str):
        return raw
    if isinstance(raw, dict) and isinstance(raw.get("name"), str):
        return raw["name"]
    return ""


def canonical_record_ref(
    name: str,
    raw: Any,
    *,
    shared_by_name: Mapping[str, Mapping[str, Any]],
    device_profile_owner: str = "S10",
) -> tuple[str, str | None]:
    if name in shared_by_name:
        return f"shared.{name}", str(shared_by_name[name].get("owner_structure_id"))
    if name == "DeviceProfile":
        return f"{device_profile_owner}.DeviceProfile", device_profile_owner
    owner: str | None = None
    if isinstance(raw, dict):
        candidate = raw.get("owner_structure_id")
        if candidate in STRUCTURE_IDS:
            owner = candidate
        reference = raw.get("ref")
        if isinstance(reference, str):
            match = re.search(r"(?:structures/|^)(S\d{2})/", reference)
            if match:
                owner = owner or match.group(1)
    if owner:
        return f"{owner}.{name}", owner
    if re.fullmatch(r"S\d{2}\.[A-Za-z][A-Za-z0-9_]*", name):
        return name, name[:3]
    return name, owner


def normalize_record_ref(
    raw: Any,
    *,
    shared_by_name: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    name = ref_name(raw)
    if not name:
        fail(f"record_refs contains an entry without a name: {raw!r}")
    normalized_ref, owner = canonical_record_ref(name, raw, shared_by_name=shared_by_name)
    result: dict[str, Any] = {
        "name": name,
        "ref": normalized_ref,
    }
    if owner:
        result["owner_structure_id"] = owner
    if isinstance(raw, dict):
        for key in ("use_vi", "description"):
            if key in raw:
                result[key] = deep_copy(raw[key])
        if isinstance(raw.get("ref"), str) and raw["ref"] != normalized_ref:
            result["original_ref"] = raw["ref"]
    return result


def normalized_source_maps(
    *,
    root: Path,
    output_dir: Path,
    common: Mapping[str, Any],
    parts: Mapping[str, Mapping[str, Any]],
    catalog: Mapping[str, Any],
) -> tuple[list[dict[str, Any]], dict[str, dict[str, str]], dict[str, list[str]]]:
    registry: list[dict[str, Any]] = []
    local_maps: dict[str, dict[str, str]] = {}
    global_map: dict[str, list[str]] = defaultdict(list)
    origins: list[tuple[str, Path, list[dict[str, Any]]]] = []
    common_path = root / "architecture" / "common-contracts.json"
    origins.append(("common-contracts", common_path, source_objects(common, common=True)))
    for name, data in parts.items():
        path = root / "architecture" / "parts" / f"{name}.json"
        origins.append((name, path, source_objects(data)))
    catalog_sources = catalog.get("sources", {})
    if catalog_sources:
        origins.append(
            (
                "settings-catalog",
                root / "research" / "lienquan-settings-catalog.json",
                source_objects({"sources": catalog_sources}),
            )
        )

    for namespace, origin_file, source_list in origins:
        local_maps[namespace] = {}
        for source in source_list:
            original_id = source.get("id")
            if original_id in local_maps[namespace]:
                fail(f"duplicate source id {original_id!r} in {origin_file}")
            normalized = normalize_source(
                root=root,
                output_dir=output_dir,
                origin_file=origin_file,
                origin_namespace=namespace,
                source=source,
            )
            normalized_id = normalized["id"]
            local_maps[namespace][str(original_id)] = normalized_id
            global_map[str(original_id)].append(normalized_id)
            registry.append(normalized)
    return registry, local_maps, dict(global_map)


def resolve_source_ref(
    source_id: str,
    *,
    namespace: str,
    local_maps: Mapping[str, Mapping[str, str]],
    global_map: Mapping[str, list[str]],
) -> str:
    if source_id in local_maps.get(namespace, {}):
        return local_maps[namespace][source_id]
    options = global_map.get(source_id, [])
    if not options:
        fail(f"source reference {source_id!r} from {namespace} does not resolve")
    if len(options) > 1:
        fail(
            f"ambiguous source reference {source_id!r} from {namespace}; "
            f"use the local source entry or a namespace: {options}"
        )
    return options[0]


def validate_and_normalize_bindings(
    *,
    catalog: Mapping[str, Any],
    binding_doc: Mapping[str, Any],
    structure_by_id: Mapping[str, Mapping[str, Any]],
) -> tuple[dict[str, Any], dict[str, list[dict[str, Any]]]]:
    groups = as_list(catalog.get("groups"), "settings catalog.groups")
    setting_by_id: dict[str, dict[str, Any]] = {}
    group_by_id: dict[str, dict[str, Any]] = {}
    group_order: list[str] = []
    for group in groups:
        g = as_dict(group, "settings catalog group")
        gid = g.get("id")
        if not isinstance(gid, str) or not SETTING_ID_RE.fullmatch(gid):
            fail(f"invalid settings catalog group id: {gid!r}")
        if gid in group_by_id:
            fail(f"duplicate settings catalog group id: {gid}")
        group_by_id[gid] = g
        group_order.append(gid)
        settings = as_list(g.get("settings"), f"settings catalog group {gid}.settings")
        for setting in settings:
            s = as_dict(setting, f"settings catalog {gid} setting")
            sid = s.get("id")
            if not isinstance(sid, str) or not SETTING_ID_RE.fullmatch(sid):
                fail(f"invalid setting id in group {gid}: {sid!r}")
            if sid in setting_by_id:
                fail(f"duplicate setting id in catalog: {sid}")
            setting_by_id[sid] = {"group_id": gid, **s}
    bindings = as_list(binding_doc.get("bindings"), "settings-bindings.bindings")
    binding_by_setting: dict[str, dict[str, Any]] = {}
    by_structure: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for raw_binding in bindings:
        raw = as_dict(raw_binding, "settings binding")
        sid = raw.get("setting_id")
        if sid not in setting_by_id:
            fail(f"binding refers to unknown setting_id {sid!r}")
        if sid in binding_by_setting:
            fail(f"setting has more than one primary binding: {sid}")
        primary = raw.get("primary_structure_id")
        if primary not in structure_by_id:
            fail(f"binding {sid} has invalid primary_structure_id {primary!r}")
        secondary = raw.get("secondary_structure_ids", [])
        if not isinstance(secondary, list) or len(secondary) != len(set(secondary)):
            fail(f"binding {sid} secondary_structure_ids must be a unique array")
        if primary in secondary:
            fail(f"binding {sid} repeats primary_structure_id in secondary ids")
        for structure_id in secondary:
            if structure_id not in structure_by_id:
                fail(f"binding {sid} has invalid secondary structure {structure_id!r}")
        config_path = raw.get("config_path")
        if not isinstance(config_path, str):
            fail(f"binding {sid} has no config_path")
        match = PATH_RE.fullmatch(config_path)
        if not match:
            fail(
                f"binding {sid} config_path must be configuration.<group>.<id> "
                f"or telemetry.<group>.<id>: {config_path!r}"
            )
        root_name, group_id, path_setting_id = match.groups()
        catalog_setting = setting_by_id[sid]
        if group_id != catalog_setting["group_id"] or path_setting_id != sid:
            fail(
                f"binding {sid} path {config_path!r} does not match catalog group "
                f"{catalog_setting['group_id']!r} and setting id"
            )
        readonly = catalog_setting.get("control_class") == "read_only_status"
        expected_root = "telemetry" if readonly else "configuration"
        if root_name != expected_root:
            fail(
                f"binding {sid} has {catalog_setting.get('control_class')!r}; "
                f"its path must start with {expected_root}."
            )
        enriched = deep_copy(raw)
        enriched.update(
            {
                "group_id": catalog_setting["group_id"],
                "label_vi": catalog_setting.get("label_vi", sid),
                "control_class": catalog_setting.get("control_class"),
                "type": catalog_setting.get("type"),
                "status_kind": "readonly" if readonly else "editable",
                "default_candidate": deep_copy(catalog_setting.get("default_candidate")),
            }
        )
        binding_by_setting[sid] = enriched
        by_structure[primary].append(enriched)

    missing = sorted(set(setting_by_id) - set(binding_by_setting))
    extra = sorted(set(binding_by_setting) - set(setting_by_id))
    if missing or extra:
        fail(f"settings bindings must cover catalog exactly; missing={missing}, extra={extra}")
    ordered = [binding_by_setting[s["id"]] for gid in group_order for s in group_by_id[gid]["settings"]]
    source_catalog = deep_copy(binding_doc.get("source_catalog", {}))
    owner_ids = source_catalog.get("structure_owner_ids") if isinstance(source_catalog, dict) else None
    if owner_ids is not None:
        if not isinstance(owner_ids, dict):
            fail("settings-bindings.source_catalog.structure_owner_ids must be an object")
        for sid in STRUCTURE_IDS:
            if owner_ids.get(sid) != structure_by_id[sid].get("key"):
                fail(
                    f"settings-bindings structure_owner_ids[{sid}] does not match "
                    f"the authoritative structure key"
                )
    normalized = {
        "design_only": bool(binding_doc.get("design_only", True)),
        "bindings": ordered,
        "source_catalog": source_catalog,
        "setting_count": len(setting_by_id),
        "group_count": len(group_by_id),
    }
    return normalized, dict(by_structure)


def normalize_structures(
    *,
    root: Path,
    parts: Mapping[str, Mapping[str, Any]],
    index_by_id: Mapping[str, Mapping[str, Any]],
    shared_by_name: Mapping[str, Mapping[str, Any]],
    local_maps: Mapping[str, Mapping[str, str]],
    global_map: Mapping[str, list[str]],
) -> tuple[list[dict[str, Any]], dict[str, dict[str, Any]], list[dict[str, Any]]]:
    all_structures: dict[str, dict[str, Any]] = {}
    origins: dict[str, str] = {}
    for part_name, data in parts.items():
        structures = as_list(data.get("structures"), f"{part_name}.structures")
        for raw in structures:
            structure = as_dict(raw, f"{part_name}.structures entry")
            validate_structure_shape(structure, part_name)
            sid = structure["id"]
            if sid in all_structures:
                fail(f"duplicate structure id across parts: {sid} ({origins[sid]} and {part_name})")
            all_structures[sid] = deep_copy(structure)
            origins[sid] = part_name
    missing = sorted(set(STRUCTURE_IDS) - set(all_structures))
    extra = sorted(set(all_structures) - set(STRUCTURE_IDS))
    if missing or extra:
        fail(f"parts must cover exactly S01..S24; missing={missing}, extra={extra}")

    device_profile = None
    for record in all_structures["S10"]["records"]:
        if record.get("name") == "DeviceProfile":
            device_profile = record
            break
    if device_profile is None:
        fail("S10 must define the canonical DeviceProfile record")

    canonical_owner: dict[str, str] = {
        name: str(record.get("owner_structure_id")) for name, record in shared_by_name.items()
    }
    canonical_owner["DeviceProfile"] = "S10"
    canonical_defs: dict[str, dict[str, Any]] = {
        name: {"name": name, "owner_structure_id": owner, "fields": deep_copy(record.get("fields", []))}
        for name, record in shared_by_name.items()
        for owner in [str(record.get("owner_structure_id"))]
    }
    canonical_defs["DeviceProfile"] = {
        "name": "DeviceProfile",
        "owner_structure_id": "S10",
        "fields": deep_copy(device_profile.get("fields", [])),
    }

    warnings: list[dict[str, Any]] = []
    normalized: list[dict[str, Any]] = []
    for sid in STRUCTURE_IDS:
        structure = deep_copy(all_structures[sid])
        part_name = origins[sid]
        structure["part_file"] = f"architecture/parts/{part_name}.json"
        structure["source_ids_original"] = list(structure["source_ids"])
        structure["source_ids"] = [
            resolve_source_ref(
                source_id,
                namespace=part_name,
                local_maps=local_maps,
                global_map=global_map,
            )
            for source_id in structure["source_ids"]
        ]

        original_refs = []
        for key in ("record_refs", "shared_record_refs", "canonical_record_refs"):
            items = structure.get(key, [])
            if not isinstance(items, list):
                fail(f"{sid}.{key} must be an array when present")
            original_refs.extend(items)
        refs_by_key = {}
        for item in original_refs:
            normalized_ref = normalize_record_ref(item, shared_by_name=shared_by_name)
            refs_by_key[normalized_ref["ref"]] = normalized_ref
        refs = list(refs_by_key.values())
        ref_keys = {item["ref"] for item in refs}
        kept_records: list[dict[str, Any]] = []
        seen_local_canonical: set[str] = set()
        for raw_record in structure["records"]:
            record = as_dict(raw_record, f"{sid}.records entry")
            name = record["name"]
            canonical = name in canonical_owner
            if not canonical:
                kept_records.append(record)
                continue
            owner = canonical_owner[name]
            canonical_ref = f"shared.{name}" if name in shared_by_name else f"S10.{name}"
            should_keep = name == "DeviceProfile" and sid == "S10" and name not in seen_local_canonical
            if should_keep:
                kept_records.append(record)
                seen_local_canonical.add(name)
                continue
            if canonical_ref not in ref_keys:
                refs.append(
                    {
                        "name": name,
                        "ref": canonical_ref,
                        "owner_structure_id": owner,
                        "use_vi": "Canonical record; duplicate local definition removed by assembler.",
                    }
                )
                ref_keys.add(canonical_ref)
            conflicts = record_conflicts(canonical_defs[name], record)
            warnings.append(
                {
                    "structure_id": sid,
                    "record_name": name,
                    "canonical_ref": canonical_ref,
                    "canonical_owner": owner,
                    "action": "removed_local_duplicate_and_used_canonical_record",
                    "conflicts": conflicts,
                    "warning_vi": (
                        f"{sid}.{name} được thay bằng {canonical_ref}; "
                        + ("có khác biệt field: " + ", ".join(conflicts) if conflicts else "fields không có khác biệt đáng kể")
                    ),
                }
            )
        structure["records"] = kept_records
        structure["record_refs"] = refs
        structure["merge_warnings"] = [w for w in warnings if w["structure_id"] == sid]
        normalized.append(structure)

    if set(all_structures) != set(STRUCTURE_IDS):
        fail("internal structure normalization did not produce all S01..S24")
    return normalized, canonical_defs, warnings


def normalize_common(
    common: Mapping[str, Any],
    *,
    source_map: Mapping[str, str],
    normalized_by_id: Mapping[str, Mapping[str, Any]],
) -> dict[str, Any]:
    result = deep_copy(common)
    normalized_sources = []
    for source in source_objects(common, common=True):
        original_id = source["id"]
        normalized_id = source_map.get(original_id, original_id)
        if normalized_id in normalized_by_id:
            normalized_sources.append(deep_copy(normalized_by_id[normalized_id]))
        else:
            normalized_sources.append({
                **deep_copy(source),
                "id": normalized_id,
                "original_id": original_id,
            })
    result["primary_sources"] = normalized_sources
    result["source_namespace"] = "common-contracts"
    result["source_file"] = "architecture/common-contracts.json"
    return result


def part_metadata(parts: Mapping[str, Mapping[str, Any]]) -> list[dict[str, Any]]:
    output: list[dict[str, Any]] = []
    for name, data in parts.items():
        metadata = {key: deep_copy(value) for key, value in data.items() if key not in {"sources", "structures"}}
        output.append(
            {
                "part": name,
                "file": f"architecture/parts/{name}.json",
                "metadata": metadata,
                "structure_ids": [s.get("id") for s in data.get("structures", [])],
            }
        )
    return output


def source_counts(
    sources: Iterable[Mapping[str, Any]],
    structures: Iterable[Mapping[str, Any]],
) -> dict[str, Any]:
    entries = list(sources)
    refs = [source_id for structure in structures for source_id in structure.get("source_ids", [])]
    by_kind = Counter(str(item.get("kind", "unknown")) for item in entries)
    by_namespace = Counter(str(item.get("namespace", "unknown")) for item in entries)
    referenced = Counter(refs)
    return {
        "total": len(entries),
        "external": sum(1 for item in entries if item.get("local_exists") is None and item.get("url")),
        "local_files": sum(item.get("local_exists") is True for item in entries),
        "by_kind": dict(sorted(by_kind.items())),
        "by_namespace": dict(sorted(by_namespace.items())),
        "structure_reference_count": len(refs),
        "referenced_unique": len(referenced),
        "unreferenced": sum(1 for item in entries if item["id"] not in referenced),
        "original_id_collision_count": sum(1 for item, count in Counter(item["original_id"] for item in entries).items() if count > 1),
    }


def structure_anchor(value: str) -> str:
    return re.sub(r"[^A-Za-z0-9_.-]", "-", value)


def esc(value: Any) -> str:
    return html.escape("" if value is None else str(value), quote=True)


def html_value(value: Any, depth: int = 0) -> str:
    if value is None:
        return "<span class=muted>—</span>"
    if isinstance(value, bool):
        return "<code>true</code>" if value else "<code>false</code>"
    if isinstance(value, (str, int, float)):
        return esc(value)
    if depth > 3:
        return f"<code>{esc(json_text(value, compact=True))}</code>"
    if isinstance(value, list):
        if not value:
            return "<span class=muted>[]</span>"
        return "<ul class=compact>" + "".join(f"<li>{html_value(item, depth + 1)}</li>" for item in value) + "</ul>"
    if isinstance(value, dict):
        rows = []
        for key, item in value.items():
            rows.append(f"<dt>{esc(key)}</dt><dd>{html_value(item, depth + 1)}</dd>")
        return "<dl class=kv>" + "".join(rows) + "</dl>"
    return esc(value)


def html_table(headers: list[str], rows: Iterable[list[str]], *, cls: str = "") -> str:
    header_html = "".join(f"<th>{esc(header)}</th>" for header in headers)
    row_html = []
    for row in rows:
        row_html.append("<tr>" + "".join(f"<td>{cell}</td>" for cell in row) + "</tr>")
    return f"<div class=table-wrap><table class='{esc(cls)}'><thead><tr>{header_html}</tr></thead><tbody>{''.join(row_html)}</tbody></table></div>"


def html_sources(source_ids: Iterable[str], source_by_id: Mapping[str, Mapping[str, Any]]) -> str:
    rows = []
    for source_id in source_ids:
        source = source_by_id[source_id]
        url = source.get("url")
        link = f"<a href='{esc(url)}'>{esc(url)}</a>" if url else "<span class=muted>no link</span>"
        rows.append([f"<code>{esc(source_id)}</code>", esc(source.get("title")), link, esc(source.get("kind"))])
    return html_table(["ID", "Nguồn", "Liên kết", "Loại"], rows)


def html_modules(modules: list[Mapping[str, Any]]) -> str:
    rows = []
    for module in modules:
        rows.append([
            f"<code>{esc(module.get('name'))}</code>",
            esc(module.get("side")),
            f"<code>{esc(module.get('proposed_path'))}</code>",
            esc(module.get("responsibility_vi")),
        ])
    return "<div class='module-table'>" + html_table(["Module", "Side", "Proposed path", "Trách nhiệm"], rows) + "</div>"


def html_records(records: list[Mapping[str, Any]]) -> str:
    if not records:
        return "<p class=muted>Không có record định nghĩa cục bộ; xem record_refs/canonical contracts.</p>"
    blocks = []
    for record in records:
        inherited = record.get("extends", record.get("extends_canonical_ref"))
        inheritance_html = f"<p>Extends: <code>{esc(inherited)}</code>; các field kế thừa nằm trong canonical contract.</p>" if inherited else ""
        rows = []
        for field in record.get("fields", []):
            description = field.get("constraints_vi", field.get("meaning_vi", ""))
            rows.append([
                f"<code>{esc(field.get('name'))}</code>",
                esc(field.get("type")),
                esc(field.get("origin")),
                esc(field.get("mutability")),
                esc(description),
            ])
        blocks.append(
            f"<details><summary><code>{esc(record.get('name'))}</code></summary>"
            + inheritance_html
            + "<div class='record-fields'>" + html_table(["Field", "Type", "Origin", "Mutability", "Constraints / meaning"], rows) + "</div>"
            + "</details>"
        )
    return "".join(blocks)


def html_record_refs(refs: list[Mapping[str, Any]]) -> str:
    if not refs:
        return "<p class=muted>Không có record reference.</p>"
    rows = []
    for ref in refs:
        rows.append([
            f"<code>{esc(ref.get('name'))}</code>",
            f"<code>{esc(ref.get('ref'))}</code>",
            esc(ref.get("owner_structure_id", "")),
            esc(ref.get("use_vi", "")),
        ])
    return html_table(["Record", "Canonical ref", "Owner", "Cách dùng"], rows)


def html_interfaces(interfaces: list[Mapping[str, Any]]) -> str:
    rows = []
    for item in interfaces:
        rows.append([
            f"<code>{esc(item.get('name'))}</code>",
            esc(item.get("direction")),
            html_value(item.get("request")),
            html_value(item.get("response")),
            html_value(item.get("errors")),
            esc(item.get("side_effects_vi", "")),
        ])
    return html_table(["Interface", "Direction", "Request", "Response", "Errors", "Side effects"], rows)


def html_flows(flows: list[Mapping[str, Any]]) -> str:
    rows = []
    for item in flows:
        steps = item.get("steps", [])
        rows.append([esc(item.get("name_vi", item.get("name", ""))), html_value(steps)])
    return html_table(["Flow", "Steps"], rows)


def html_persistence(items: list[Mapping[str, Any]]) -> str:
    rows = []
    for item in items:
        rows.append([
            f"<code>{esc(item.get('path_template', item.get('path', '')))}</code>",
            esc(item.get("contents_vi", item.get("contents", ""))),
            esc(item.get("lifecycle_vi", item.get("lifecycle", ""))),
        ])
    return html_table(["Path template", "Contents", "Lifecycle"], rows)


def svg_system_map(index: list[Mapping[str, Any]]) -> str:
    width, height = 1220, 650
    box_w, box_h = 270, 65
    x_gap, y_gap = 30, 35
    margin_x, margin_y = 20, 28
    positions: dict[str, tuple[int, int]] = {}
    for number, item in enumerate(index):
        col, row = number % 4, number // 4
        positions[item["id"]] = (margin_x + col * (box_w + x_gap), margin_y + row * (box_h + y_gap))
    links = [
        ("S01", "S02"), ("S02", "S03"), ("S03", "S04"), ("S04", "S05"),
        ("S05", "S06"), ("S06", "S07"), ("S10", "S11"), ("S11", "S12"),
        ("S10", "S21"), ("S13", "S14"), ("S14", "S15"), ("S20", "S22"),
        ("S21", "S22"), ("S08", "S09"),
    ]
    lines = [
        f"<svg class='system-svg' viewBox='0 0 {width} {height}' role='img' aria-label='Sơ đồ 24 structure'>",
        "<defs><marker id='arrow' viewBox='0 0 10 10' refX='8' refY='5' markerWidth='6' markerHeight='6' orient='auto-start-reverse'><path d='M 0 0 L 10 5 L 0 10 z' fill='currentColor'/></marker></defs>",
        "<g class='svg-links'>",
    ]
    for left, right in links:
        x1, y1 = positions[left]
        x2, y2 = positions[right]
        lines.append(
            f"<line x1='{x1 + box_w / 2:.1f}' y1='{y1 + box_h / 2:.1f}' "
            f"x2='{x2 + box_w / 2:.1f}' y2='{y2 + box_h / 2:.1f}' marker-end='url(#arrow)'/>"
        )
    lines.append("</g>")
    for item in index:
        sid = item["id"]
        x, y = positions[sid]
        short_name = str(item["name_vi"])
        if len(short_name) > 31:
            short_name = short_name[:29] + "…"
        lines.append(
            f"<a href='#{esc(sid)}'><rect x='{x}' y='{y}' width='{box_w}' height='{box_h}' rx='9'/>"
            f"<text x='{x + 12}' y='{y + 24}'>{esc(sid)} · {esc(item['key'])}</text>"
            f"<text class='svg-name' x='{x + 12}' y='{y + 46}'>{esc(short_name)}</text></a>"
        )
    lines.append("</svg>")
    return "".join(lines)


def html_system_map(index: list[Mapping[str, Any]]) -> str:
    by_id = {item["id"]: item for item in index}
    groups = [
        ("Host và vòng đời VM", ["S01", "S02", "S03", "S04", "S05", "S06", "S07"]),
        ("Model, IMEI và định danh", ["S10", "S11", "S12"]),
        ("Root và bộ nhớ cùng phiên", ["S13", "S14", "S15"]),
        ("Hình ảnh và tương tác", ["S08", "S09", "S17", "S18", "S19"]),
        ("Mạng, dịch vụ và game", ["S16", "S20", "S21", "S22"]),
        ("Cập nhật và ranh giới hệ thống", ["S23", "S24"]),
    ]
    blocks = ["<div class='architecture-map' role='group' aria-label='24 cấu trúc, phân theo trách nhiệm'>"]
    for title, ids in groups:
        blocks.append(f"<section><h3>{esc(title)}</h3><ul>")
        for sid in ids:
            blocks.append(f"<li><a href='#{sid}'><code>{sid}</code> {esc(by_id[sid]['name_vi'])}</a></li>")
        blocks.append("</ul></section>")
    blocks.append("</div><p><code>Settings → ProfileCompiler → BootPlan → Android guest → game + root reader</code></p>")
    return "".join(blocks)


def html_identity_matrix(matrix: Mapping[str, Any]) -> str:
    rows = []
    for item in matrix.get("rows", []):
        owner = item.get("owner_structure_id", "")
        scope = "<p>" + esc(item.get("scope_vi")) + "</p><p>" + esc(item.get("source_vi")) + "</p><p><small>" + esc(item.get("api_surface_vi")) + "</small></p>"
        control = "<p>" + esc(item.get("format_vi")) + "</p><p>" + esc(item.get("editable_vi")) + "</p><p><strong>Áp dụng:</strong> " + esc(item.get("apply_vi")) + "</p>"
        lifecycle = "<ul>" + "".join(f"<li><strong>{label}:</strong> {esc(item.get(key))}</li>" for label, key in [
            ("Reboot", "reboot_vi"), ("Factory reset", "factory_reset_vi"), ("Clone mới", "clone_new_device_vi")]) + "</ul><p>" + esc(item.get("notes_vi")) + "</p>"
        rows.append([f"<strong>{esc(item.get('name_vi'))}</strong><br><a href='#{esc(owner)}'>{esc(owner)}</a>", scope, control, lifecycle])
    return "<p>" + esc(matrix.get("scope_note_vi")) + "</p>" + html_table(["Nhóm định danh", "Phạm vi và nguồn", "Dữ liệu và điều khiển", "Vòng đời"], rows)


def mermaid_system(index: list[Mapping[str, Any]], structures: Mapping[str, Mapping[str, Any]]) -> str:
    lines = [
        "flowchart TD",
        "  %% Dependencies may contain cycles; this is an architecture map, not a boot DAG.",
    ]
    for item in index:
        sid = item["id"]
        label = f"{sid} {item['key']}<br/>{item['name_vi']}".replace('"', "'")
        lines.append(f'  {sid}["{label}"]')
    for sid in STRUCTURE_IDS:
        for dependency in structures[sid].get("depends_on", []):
            lines.append(f"  {dependency} --> {sid}")
    lines.append("  classDef platform fill:#eaf2ff,stroke:#4267a8,color:#10243e;")
    lines.append("  class S04,S05,S06,S08,S09,S16,S17,S18,S19 platform;")
    return "\n".join(lines) + "\n"


def mermaid_identity() -> str:
    return """flowchart LR
  user["User settings\nconfiguration.<group>.<id>"] --> control["S02 ControlPlane\nrevision + provenance"]
  control --> profile["S10 DeviceProfile\nmodel/build/display"]
  profile --> identity["S11 IdentityBundle\nmodem/SIM/link identities"]
  identity --> appid["S12 App identity\nprovider-scoped observations"]
  profile --> trust["S21 Google integration\nverdict is observation"]
  control --> boot["S03 BootPlan\nsession_epoch"]
  boot --> guest["S05/S06 Guest + image\nARM64 root-capable design"]
  guest --> root["S13 Root control\npolicy + daemon"]
  root --> reader["S14 Process reader\nread-only bounded path"]
  guest --> adb["S20 ADB/agent\nhandshake + fencing"]
  reader --> game["S22 Game compatibility\nLiên Quân gate unresolved"]
  trust --> game
  appid --> game
  game --> observation["telemetry.<group>.<id>\nexternal result observed"]
"""


def css_and_html(
    *,
    blueprint: Mapping[str, Any],
    source_by_id: Mapping[str, Mapping[str, Any]],
    structures: Mapping[str, Mapping[str, Any]],
    bindings_by_structure: Mapping[str, list[Mapping[str, Any]]],
    optional_matrix: Any,
) -> str:
    common = blueprint["common"]
    index = blueprint["structure_index"]
    source_counts_value = blueprint["source_counts"]
    warnings = blueprint["record_merge_warnings"]
    title = "Android Emulator · Blueprint"
    html_parts: list[str] = [
        "<!doctype html>",
        "<html lang='vi'>",
        "<head>",
        "<meta charset='utf-8'>",
        "<meta name='viewport' content='width=device-width, initial-scale=1'>",
        "<link rel='icon' href='data:,'>",
        f"<title>{esc(title)}</title>",
        "<style>",
        ":root{color-scheme:light dark;--bg:Canvas;--fg:CanvasText;--muted:GrayText;--line:color-mix(in srgb,CanvasText 22%,transparent);--panel:color-mix(in srgb,Canvas 94%,CanvasText 6%);--accent:LinkText;--code:color-mix(in srgb,Canvas 92%,CanvasText 8%)}",
        "*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:15px/1.5 system-ui,-apple-system,BlinkMacSystemFont,'Segoe UI',sans-serif}main{max-width:1500px;margin:auto;padding:28px 32px 72px}h1{font-size:2rem;margin:0 0 6px}h2{margin:40px 0 12px;padding-top:12px;border-top:1px solid var(--line)}h3{margin:24px 0 8px}h4{margin:16px 0 6px}p{max-width:1100px}.muted{color:var(--muted)}.notice{border-left:4px solid var(--accent);padding:12px 16px;background:var(--panel);margin:16px 0}.table-wrap{overflow:auto;margin:8px 0 18px}table{border-collapse:collapse;width:100%;min-width:680px}th,td{border-bottom:1px solid var(--line);padding:8px 10px;text-align:left;vertical-align:top}th{font-weight:650;background:var(--panel)}code,pre{font-family:ui-monospace,SFMono-Regular,Menlo,monospace}code{background:var(--code);border-radius:4px;padding:1px 4px;overflow-wrap:anywhere}pre{white-space:pre-wrap;background:var(--panel);border:1px solid var(--line);padding:12px;overflow:auto;max-height:520px}a{color:var(--accent)}nav ul,.compact{margin:6px 0;padding-left:22px}.index-grid{columns:3;column-gap:28px}.index-grid li{break-inside:avoid;margin:3px 0}.kv{display:grid;grid-template-columns:minmax(130px,220px) 1fr;gap:4px 12px;margin:6px 0}.kv dt{font-weight:650}.kv dd{margin:0}.pill{display:inline-block;border:1px solid var(--line);border-radius:999px;padding:2px 8px;margin:2px 4px 2px 0}.section-head{display:flex;justify-content:space-between;gap:16px;align-items:baseline}.status{color:var(--muted);font-size:.9em}.system-svg{width:100%;height:auto;border:1px solid var(--line);background:var(--panel);margin:8px 0 12px}.system-svg rect{fill:var(--panel);stroke:var(--accent);stroke-width:1.4}.system-svg text{fill:var(--fg);font:13px ui-monospace,SFMono-Regular,Menlo,monospace}.system-svg .svg-name{font:12px system-ui,sans-serif}.svg-links{color:var(--muted);stroke:currentColor;stroke-width:1;stroke-dasharray:4 4}.two-col{display:grid;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));gap:18px}.two-col>section,.card{border:1px solid var(--line);padding:14px;background:var(--panel)}details{border:1px solid var(--line);padding:8px 10px;margin:8px 0;background:var(--panel)}summary{cursor:pointer;font-weight:650}.small{font-size:.9em}footer{margin-top:48px;color:var(--muted);border-top:1px solid var(--line);padding-top:16px}@media(max-width:900px){main{padding:22px 16px}.index-grid{columns:1}table{min-width:560px}}",
        ".architecture-map{display:grid;grid-template-columns:repeat(auto-fit,minmax(min(100%,280px),1fr));gap:8px 28px}.architecture-map h3{margin-top:12px}.architecture-map ul{padding-left:22px}.architecture-map li{margin:8px 0}section:target>div>h2,section:target>h2{color:var(--accent)}.section-head{flex-wrap:wrap}nav a{overflow-wrap:anywhere}",
        ".record-fields table,.module-table table{table-layout:fixed;min-width:960px}.record-fields th:nth-child(1){width:16%}.record-fields th:nth-child(2){width:18%}.record-fields th:nth-child(3){width:18%}.record-fields th:nth-child(4){width:14%}.record-fields th:nth-child(5){width:34%}.module-table th:nth-child(1){width:18%}.module-table th:nth-child(2){width:12%}.module-table th:nth-child(3){width:30%}.module-table th:nth-child(4){width:40%}td{overflow-wrap:anywhere}",
        "body{overflow-wrap:anywhere}.kv{grid-template-columns:minmax(100px,220px) minmax(0,1fr)}.two-col{grid-template-columns:repeat(auto-fit,minmax(min(100%,320px),1fr))}@media(max-width:600px){.kv{grid-template-columns:1fr}.kv dd{margin-bottom:8px}}",
        "</style>",
        "</head>",
        "<body><main>",
        f"<h1>{esc(title)}</h1>",
        "<p class=muted>Assembler-generated design document. Các path implementation là proposed path; không phải source code hiện có.</p>",
        "<div class=notice><strong>Trạng thái:</strong> <code>architecture_design_only</code>. Blueprint mô tả contract, trust boundary, dependency và acceptance; không tuyên bố emulator đã được implement hoặc Play Integrity đã pass.</div>",
        "<nav aria-label='Đi đến nội dung'><p><a href='#structure-index'>24 cấu trúc</a> · <a href='#identity-lifecycle-matrix'>IMEI và định danh</a> · <a href='#contracts-files'>Schema và profile mẫu</a> · <a href='#common-contracts'>Hợp đồng dùng chung</a> · <a href='#settings-bindings'>Settings và owner</a></p></nav>",
        "<h2 id='system-map'>Sơ đồ hệ thống</h2>",
        "<p>Chọn một cấu trúc để đọc module và hợp đồng dữ liệu. <a href='maps/system.mmd'>Dependency map</a> và <a href='maps/identity-flow.mmd'>identity/session flow</a> có source Mermaid riêng; dependency giữa các subsystem có thể có chu trình phối hợp.</p>",
        html_system_map(index),
        "<h2 id='structure-index'>24 structure</h2>",
        "<ol class='index-grid'>",
    ]
    for item in index:
        html_parts.append(
            f"<li><a href='#{esc(item['id'])}'><code>{esc(item['id'])}</code> {esc(item['name_vi'])}</a> "
            f"<span class=muted>({esc(item['key'])})</span></li>"
        )
    html_parts.extend(["</ol>", "<h2 id='requirements'>Yêu cầu và phạm vi</h2>"])
    html_parts.append(html_table(["Key", "Value"], [[f"<code>{esc(k)}</code>", html_value(v)] for k, v in common.get("requirements", {}).items()]))
    html_parts.append("<h2 id='contracts-files'>Schema và profile mẫu</h2><ul>"
                      "<li><a href='contracts/instance-spec.schema.json'>InstanceSpec schema</a>: cấu hình mong muốn, typed scalar/enum/range và scope.</li>"
                      "<li><a href='contracts/identity-bundle.schema.json'>IdentityBundle schema</a>: compiled modem/SIM/link graph; Luhn/coherence là semantic checks của compiler.</li>"
                      "<li><a href='contracts/agent-envelope.schema.json'>AgentEnvelope schema</a>: session/epoch/revision và RPC framing.</li>"
                      "<li><a href='contracts/telemetry.schema.json'>Telemetry schema</a>: observations chỉ đọc.</li>"
                      "<li><a href='examples/lienquan-m3pro.draft.json'>Profile M3 Pro/Liên Quân dạng draft</a>: defaults và các ref/ID chưa resolve, chưa phải bootable profile.</li></ul>"
                      "<p>Schema đang ở mức thiết kế: một số object phức tạp và payload RPC được mô tả chi tiết trong record/interface; dynamic host limits và identifier coherence cần compiler/semantic validation khi triển khai.</p>")
    html_parts.append("<h2 id='common-contracts'>Common contracts authoritative</h2>")
    html_parts.append("<p>Common contract giữ shared records, lifecycle, layout, storage và slices. Record trùng trong parts đã bị loại khỏi phần hiển thị fields; xem merge warnings.</p>")
    shared_records = common.get("shared_records", [])
    html_parts.append("<h3>Shared records</h3>")
    html_parts.append(html_records(shared_records))
    html_parts.append("<h3>Design decisions</h3>")
    html_parts.append(html_table(["ID", "Quyết định", "Basis"], [[f"<code>{esc(x.get('id'))}</code>", esc(x.get('decision_vi')), esc(x.get('basis_vi'))] for x in common.get("design_decisions", [])]))
    html_parts.append("<h3>Configuration lifecycle</h3>")
    html_parts.append(html_table(["Event", "Hardware identity", "Android/app identity", "Network", "Memory handles"], [[esc(x.get("event")), esc(x.get("hardware_identity")), esc(x.get("android_app_identity")), esc(x.get("network")), esc(x.get("memory_handles"))] for x in common.get("configuration_lifecycle", [])]))
    html_parts.append("<h3>Proposed repository layout</h3>")
    html_parts.append(html_table(["Path", "Owners", "Purpose"], [[f"<code>{esc(x.get('path'))}</code>", html_value(x.get("owners")), esc(x.get("purpose_vi"))] for x in common.get("proposed_repository_layout", [])]))
    html_parts.append("<h3>Proposed instance storage</h3>")
    html_parts.append(html_table(["Path", "Purpose"], [[f"<code>{esc(x.get('path'))}</code>", esc(x.get("purpose_vi"))] for x in common.get("proposed_instance_storage", [])]))
    html_parts.append("<h3>Implementation slices</h3>")
    html_parts.append(html_table(["ID", "Slice", "Structures", "Output"], [[f"<code>{esc(x.get('id'))}</code>", esc(x.get("name_vi")), html_value(x.get("structures")), esc(x.get("output_vi"))] for x in common.get("implementation_slices", [])]))
    html_parts.append("<h2 id='settings-bindings'>Settings bindings</h2>")
    html_parts.append("<p>Catalog setting có đúng một primary owner. <code>configuration.&lt;group&gt;.&lt;id&gt;</code> là control; <code>telemetry.&lt;group&gt;.&lt;id&gt;</code> là read-only status.</p>")
    for sid in STRUCTURE_IDS:
        rows = []
        for binding in bindings_by_structure.get(sid, []):
            rows.append([
                f"<code>{esc(binding.get('setting_id'))}</code>",
                esc(binding.get("group_id")),
                esc(binding.get("label_vi")),
                f"<code>{esc(binding.get('config_path'))}</code>",
                esc(binding.get("apply_phase")),
                esc(binding.get("status_kind")),
                esc(binding.get("notes_vi", "")),
            ])
        if rows:
            html_parts.append(f"<details id='bindings-{esc(sid)}'><summary>{esc(sid)} · {esc(structures[sid]['name_vi'])} ({len(rows)} settings)</summary>")
            html_parts.append(html_table(["Setting", "Group", "Label", "Path", "Apply", "Kind", "Notes"], rows))
            html_parts.append("</details>")
    html_parts.append("<h2 id='identity-flow'>Identity and session flow</h2><pre><code>" + esc(blueprint["identity_flow_ascii"]) + "</code></pre>")
    if optional_matrix is not None:
        html_parts.append("<h2 id='identity-lifecycle-matrix'>IMEI / identity lifecycle matrix</h2>")
        html_parts.append(html_identity_matrix(optional_matrix))
    identity_setting = next((setting for group in blueprint["settings_catalog"]["groups"] for setting in group["settings"] if setting["id"] == "identity_telephony_bundle"), None)
    if identity_setting:
        controls = identity_setting["options_or_range"].get("field_controls", [])
        html_parts.append("<h3>Các control bên trong IdentityBundle</h3><p>IMEI, SIM và link identities được mô tả bằng field cụ thể trong composite control; số lượng setting không tăng theo số field lồng nhau.</p>")
        html_parts.append(html_table(["Field", "Input modes", "Mutability", "Apply phase"], [[f"<code>{esc(item.get('path'))}</code>", html_value(item.get("input_modes")), esc(item.get("mutability")), esc(item.get("apply_phase"))] for item in controls]))
    html_parts.append("<h2 id='structures'>Detailed structures</h2>")
    source_by_id = dict(source_by_id)
    for sid in STRUCTURE_IDS:
        structure = structures[sid]
        dependency_links = []
        for dep in structure.get("depends_on", []):
            dependency_links.append(f"<a class=pill href='#{esc(dep)}'><code>{esc(dep)}</code> {esc(structures[dep]['key'])}</a>")
        warning_html = ""
        if structure.get("merge_warnings"):
            warning_html = "<details><summary>Merge warnings</summary>" + html_value(structure["merge_warnings"]) + "</details>"
        html_parts.extend([
            f"<section id='{esc(sid)}'>",
            f"<div class=section-head><h2>{esc(sid)} · {esc(structure.get('name_vi'))}</h2><span class=status>{esc(structure.get('status'))} · <a href='#structure-index'>index</a></span></div>",
            f"<p><strong>Key:</strong> <code>{esc(structure.get('key'))}</code></p>",
            f"<p>{esc(structure.get('purpose_vi'))}</p>",
            f"<p><strong>Dependencies:</strong> {''.join(dependency_links) or '<span class=muted>none</span>'}</p>",
            "<h3>Modules</h3>", html_modules(structure.get("modules", [])),
            "<h3>Records defined here</h3>", html_records(structure.get("records", [])),
            "<h3>Record references</h3>", html_record_refs(structure.get("record_refs", [])),
            warning_html,
            "<h3>Interfaces</h3>", html_interfaces(structure.get("interfaces", [])),
            "<h3>Flows</h3>", html_flows(structure.get("flows", [])),
            ("<details><summary>State machine Mermaid</summary><pre><code>" + esc(structure["graph_mermaid"]) + "</code></pre></details>" if structure.get("graph_mermaid") else ""),
            "<h3>Persistence</h3>", html_persistence(structure.get("persistence", [])),
            "<h3>Failure modes</h3>", html_value(structure.get("failure_modes_vi")),
            "<h3>Acceptance</h3>", html_value(structure.get("acceptance_vi")),
            "<h3>Unknowns</h3>", html_value(structure.get("unknowns_vi")),
            "<h3>Evidence sources</h3>", html_sources(structure.get("source_ids", []), source_by_id),
            "</section>",
        ])
    html_parts.append("<h2 id='record-merge-warnings'>Record merge warnings</h2>")
    html_parts.append(html_value(warnings) if warnings else "<p class=muted>Không có duplicate canonical record cần merge.</p>")
    html_parts.append("<h2 id='sources'>Source bibliography</h2>")
    source_rows = []
    for source in source_by_id.values():
        url = source.get("url")
        link = f"<a href='{esc(url)}'>{esc(url)}</a>" if url else "<span class=muted>no link</span>"
        source_rows.append([f"<code>{esc(source['id'])}</code>", esc(source.get("original_id")), esc(source.get("title")), link, esc(source.get("kind")), esc(source.get("origin_file"))])
    html_parts.append(html_table(["Normalized ID", "Original ID", "Title", "Link", "Kind", "Origin"], source_rows))
    html_parts.append("<h2 id='validation'>Assembly validation</h2>")
    html_parts.append(html_table(["Metric", "Value"], [[f"<code>{esc(k)}</code>", html_value(v)] for k, v in {**blueprint["validation"], "source_counts": source_counts_value}.items()]))
    html_parts.append("<footer>Generated by <code>architecture/assemble_blueprint.py</code>. Không có external JavaScript hoặc network fetch.</footer></main></body></html>")
    return "".join(html_parts)


def atomic_write(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", encoding="utf-8", dir=path.parent, delete=False) as handle:
        temp_path = Path(handle.name)
        handle.write(content)
    os.replace(temp_path, path)


def build_blueprint(root: Path) -> tuple[dict[str, Any], str, str, str]:
    architecture_dir = root / "architecture"
    common_path = architecture_dir / "common-contracts.json"
    common = load_json(common_path)
    parts: dict[str, dict[str, Any]] = {}
    for name in REQUIRED_PARTS:
        parts[name] = load_json(architecture_dir / "parts" / f"{name}.json")
    binding_doc = load_json(architecture_dir / "parts" / "settings-bindings.json")
    catalog = load_json(root / "research" / "lienquan-settings-catalog.json")

    index, index_by_id = validate_common(common)
    registry, local_maps, global_map = normalized_source_maps(
        root=root,
        output_dir=architecture_dir,
        common=common,
        parts=parts,
        catalog=catalog,
    )
    structures, canonical_defs, merge_warnings = normalize_structures(
        root=root,
        parts=parts,
        index_by_id=index_by_id,
        shared_by_name={
            str(record["name"]): record for record in common.get("shared_records", [])
        },
        local_maps=local_maps,
        global_map=global_map,
    )
    structure_by_id = {s["id"]: s for s in structures}
    normalized_bindings, bindings_by_structure = validate_and_normalize_bindings(
        catalog=catalog,
        binding_doc=binding_doc,
        structure_by_id=structure_by_id,
    )

    common_source_map = local_maps.get("common-contracts", {})
    source_by_id = {source["id"]: source for source in registry}
    normalized_common = normalize_common(
        common,
        source_map=common_source_map,
        normalized_by_id=source_by_id,
    )
    optional_path = architecture_dir / "identity-lifecycle-matrix.json"
    optional_matrix = load_json(optional_path) if optional_path.exists() else None
    identity_flow_ascii = (
        "configuration.<group>.<id> -> S02 revision/provenance -> S10 DeviceProfile -> "
        "S11 IdentityBundle -> S03 BootPlan/session_epoch -> S05/S06 guest -> "
        "S13 root policy + S14 reader -> S20 fenced agent -> S22 game observation; "
        "S21 Google verdict remains telemetry, not a writable setting."
    )
    source_count_data = source_counts(registry, structures)
    dependency_edges = sum(len(s.get("depends_on", [])) for s in structures)
    validation = {
        "structure_count": len(structures),
        "structure_ids_exact": [s["id"] for s in structures] == list(STRUCTURE_IDS),
        "dependency_edges": dependency_edges,
        "dependency_cycles_allowed": True,
        "settings_count": normalized_bindings["setting_count"],
        "binding_count": len(normalized_bindings["bindings"]),
        "unique_binding_setting_count": len({b["setting_id"] for b in normalized_bindings["bindings"]}),
        "record_merge_warning_count": len(merge_warnings),
        "optional_identity_lifecycle_matrix": optional_matrix is not None,
        "module_count": sum(len(s.get("modules", [])) for s in structures),
        "local_record_count": sum(len(s.get("records", [])) for s in structures),
        "shared_record_count": len(common.get("shared_records", [])),
        "local_record_field_count": sum(len(record.get("fields", [])) for s in structures for record in s.get("records", [])),
        "interface_count": sum(len(s.get("interfaces", [])) for s in structures),
        "flow_count": sum(len(s.get("flows", [])) for s in structures),
    }
    blueprint: dict[str, Any] = {
        "schema_version": "android-emulator-blueprint-0.1.0",
        "generated_at_utc": _datetime.datetime.now(_datetime.timezone.utc).replace(microsecond=0).isoformat(),
        "design_only": True,
        "root_relative": ".",
        "common": normalized_common,
        "part_metadata": part_metadata(parts),
        "structure_index": deep_copy(index),
        "structures": structures,
        "canonical_records": list(canonical_defs.values()),
        "record_merge_warnings": merge_warnings,
        "settings_catalog": deep_copy(catalog),
        "settings_bindings": normalized_bindings,
        "source_registry": registry,
        "source_counts": source_count_data,
        "optional_artifacts": {
            "identity_lifecycle_matrix": deep_copy(optional_matrix),
        },
        "validation": validation,
        "identity_flow_ascii": identity_flow_ascii,
    }
    html_output = css_and_html(
        blueprint=blueprint,
        source_by_id=source_by_id,
        structures=structure_by_id,
        bindings_by_structure=bindings_by_structure,
        optional_matrix=optional_matrix,
    )
    system_mmd = mermaid_system(index, structure_by_id)
    identity_mmd = mermaid_identity()
    return blueprint, html_output, system_mmd, identity_mmd


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="repository root; defaults to the parent of architecture/",
    )
    parser.add_argument("--check-only", action="store_true", help="validate and assemble in memory without writing outputs")
    args = parser.parse_args(argv)
    root = args.root.expanduser().resolve()
    try:
        blueprint, html_output, system_mmd, identity_mmd = build_blueprint(root)
        if not args.check_only:
            architecture_dir = root / "architecture"
            atomic_write(architecture_dir / "blueprint.json", json_text(blueprint) + "\n")
            atomic_write(architecture_dir / "index.html", html_output)
            atomic_write(architecture_dir / "maps" / "system.mmd", system_mmd)
            atomic_write(architecture_dir / "maps" / "identity-flow.mmd", identity_mmd)
        print(
            "validated 24 structures, "
            f"{len(blueprint['settings_bindings']['bindings'])} settings bindings, "
            f"{blueprint['source_counts']['total']} sources"
            + (" (check only)" if args.check_only else "; outputs written")
        )
        return 0
    except AssemblyError as exc:
        print(f"assemble_blueprint: ERROR: {exc}", file=sys.stderr)
        return 2
    except OSError as exc:
        print(f"assemble_blueprint: filesystem error: {exc}", file=sys.stderr)
        return 3


if __name__ == "__main__":
    raise SystemExit(main())
