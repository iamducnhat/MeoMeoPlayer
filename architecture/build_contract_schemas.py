#!/usr/bin/env python3
"""Generate design contracts and draft fixtures; this does not run an emulator."""
from copy import deepcopy
from pathlib import Path
import json
import re

BASE = Path(__file__).resolve().parent
CATALOG = BASE.parent / "research/lienquan-settings-catalog.json"
DRAFT = "https://json-schema.org/draft/2020-12/schema"


def write(relative, value):
    path = BASE / relative
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n")


def obj(properties, required=(), **extra):
    return {"type": "object", "properties": properties, "required": list(required),
            "additionalProperties": False, **extra}


def nullable(schema):
    return {"anyOf": [schema, {"type": "null"}]}


def setting_schema(setting):
    kind = setting["type"]
    options = setting["options_or_range"]
    default = setting["default_candidate"]
    if kind == "enum":
        value = {"enum": options.get("options", [])}
        if not value["enum"]:
            raise ValueError(f"Missing enum options: {setting['id']}")
        if default is not None and default not in value["enum"]:
            raise ValueError(f"Enum default outside options: {setting['id']}: {default!r}")
    else:
        value = {"type": "string" if kind == "path" else kind}
        if kind in {"integer", "number"}:
            for key, out in (("min", "minimum"), ("max", "maximum")):
                bound = options.get(key)
                if isinstance(bound, (int, float)):
                    value[out] = bound
                elif bound is not None:
                    value.setdefault("x-dynamic-bounds", {})[key] = bound
        if kind == "object":
            if default is not None and not isinstance(default, dict):
                raise ValueError(f"Object setting has non-object default: {setting['id']}")
            value["additionalProperties"] = True
            value["x-object-contract"] = "Detailed fields and semantic rules are in structure records and identity-bundle.schema.json; not all objects are fully closed schemas yet."
            if setting["id"] == "guest_resolution":
                value = obj({"width": {"type": "integer", "minimum": 1},
                             "height": {"type": "integer", "minimum": 1}}, ["width", "height"])
        if kind == "string" and default is not None and not isinstance(default, str):
            raise ValueError(f"String default type mismatch: {setting['id']}")
    if default is None:
        value = nullable(value)
    value.update({"title": setting["label_vi"], "description": setting["purpose"],
                  "default": deepcopy(default), "x-setting-id": setting["id"],
                  "x-apply-phase": setting["hot_change"],
                  "x-support-status": setting["support_status"],
                  "x-semantic-constraints": options.get("constraints", [])})
    return value


def identity_record_schema(record):
    """Keep compiled field names/types aligned with the S11 record definitions."""
    properties = {}
    for field in record["fields"]:
        declared = field["type"]
        is_nullable = declared.endswith("_or_null")
        base = declared.removesuffix("_or_null")
        if base.startswith("enum(") and base.endswith(")"):
            schema = {"enum": base[5:-1].split(",")}
        elif base.startswith("integer") or base.startswith("uint") or base == "int":
            schema = {"type": "integer"}
            match = re.search(r">=\s*([0-9]+)", base)
            if match:
                schema["minimum"] = int(match.group(1))
        elif base.startswith("array<"):
            schema = {"type": "array", "items": {"type": "string"}}
        elif base == "boolean":
            schema = {"type": "boolean"}
        elif base == "object":
            schema = {"type": "object", "additionalProperties": True}
        else:
            schema = {"type": "string"}
        patterns = {
            "imei": "^[0-9]{15}$", "imeisv": "^[0-9]{16}$",
            "mcc": "^[0-9]{3}$", "mnc": "^[0-9]{2,3}$",
            "imsi": "^[0-9]{5,15}$", "eid": "^[0-9]{32}$",
            "guest_mac": "^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$"
        }
        if field["name"] in patterns:
            schema["pattern"] = patterns[field["name"]]
        if is_nullable:
            schema = nullable(schema)
        schema["description"] = field["constraints_vi"]
        schema["x-origin"] = field["origin"]
        schema["x-mutability"] = field["mutability"]
        properties[field["name"]] = schema
    return obj(properties, list(properties))


def generate():
    catalog = json.loads(CATALOG.read_text())
    editable, observed, example_configuration = {}, {}, {}
    for group in catalog["groups"]:
        controls, statuses, defaults = {}, {}, {}
        for setting in group["settings"]:
            schema = setting_schema(setting)
            if setting["control_class"] == "read_only_status":
                schema["readOnly"] = True
                statuses[setting["id"]] = schema
            else:
                controls[setting["id"]] = schema
                defaults[setting["id"]] = deepcopy(setting["default_candidate"])
        if controls:
            editable[group["id"]] = obj(controls)
            example_configuration[group["id"]] = defaults
        if statuses:
            observed[group["id"]] = obj(statuses)

    uuid = {"type": "string", "format": "uuid"}
    positive = {"type": "integer", "minimum": 1, "maximum": 9007199254740991}
    profile = {
        "$schema": DRAFT,
        "title": "InstanceSpec draft 0.1 — requested editable configuration",
        **obj({
            "schema_version": {"const": "0.1.0"},
            "instance_id": uuid,
            "name": {"type": "string", "minLength": 1},
            "desired_revision": positive,
            "requirements": obj({
                "root_required": {"const": True},
                "process_memory_reader_required": {"const": True},
                "same_guest_and_live_session_required": {"const": True}
            }, ["root_required", "process_memory_reader_required", "same_guest_and_live_session_required"]),
            "identity_seed_ref": nullable({"type": "string"}),
            "profile_refs": {"type": "array", "items": obj({
                "kind": {"enum": ["model", "input", "app_compatibility", "image"]},
                "id": {"type": "string"}, "version": nullable({"type": "string"}),
                "digest": nullable({"type": "string"}),
                "resolution_state": {"enum": ["unresolved", "pinned"]}
            }, ["kind", "id", "version", "digest", "resolution_state"])},
            "configuration": obj(editable)
        }, ["schema_version", "instance_id", "name", "desired_revision", "requirements", "configuration"]),
        "x-status": "design_only",
        "x-compile-boundary": "A valid requested draft can still contain unresolved nulls. BootPlan compilation must resolve artifacts, identifiers and runtime-dependent constraints before boot.",
        "x-schema-coverage": "Scalar/enum/range fields closed; some complex object contracts remain described in the detailed structure records. Dynamic host limits are semantic constraints."
    }
    telemetry = {"$schema": DRAFT, "title": "Observed telemetry — never an editable configuration patch",
                 **obj(observed), "readOnly": True, "x-status": "design_only"}

    identity = {
        "$schema": DRAFT,
        "title": "IdentityBundle — compiled virtual device identity graph",
        **obj({
            "schema_version": {"const": "0.1.0"}, "bundle_id": uuid, "instance_id": uuid,
            "config_revision": positive,
            "identity_epoch": positive,
            "hardware": obj({"serial": {"type": "string", "minLength": 1}}, ["serial"]),
            "logical_modems": {"type": "array", "items": {"$ref": "#/$defs/VirtualModemIdentity"}},
            "sim_slots": {"type": "array", "items": {"$ref": "#/$defs/SimSlot"}},
            "sim_profiles": {"type": "array", "items": {"$ref": "#/$defs/VirtualSimProfile"}},
            "links": {"type": "array", "items": {"$ref": "#/$defs/LinkIdentity"}},
            "app_scope_policy": obj({
                "android_id_scope": {"const": "signing_key_user_device"},
                "android_id_reset_policy": {"const": "android_framework_semantics"},
                "gaid_policy": {"const": "provider_observation"},
                "app_set_id_policy": {"const": "provider_observation"},
                "gsf_android_id_policy": {"const": "provider_observation"},
                "app_sdk_id_policy": {"const": "provider_observation"}
            }, ["android_id_scope", "android_id_reset_policy", "gaid_policy", "app_set_id_policy", "gsf_android_id_policy", "app_sdk_id_policy"]),
            "provenance": {"type": "array", "items": obj({
                "subject_ref": {"type": "string"},
                "origin": {"enum": ["generated_virtual", "user_supplied", "verified_dataset", "platform_observed", "provider_observed"]},
                "format_valid": {"type": "boolean"},
                "allocation_verified": nullable({"type": "boolean"})
            }, ["subject_ref", "origin", "format_valid", "allocation_verified"])}
        }, ["schema_version", "bundle_id", "instance_id", "config_revision", "identity_epoch", "hardware", "logical_modems", "sim_slots", "sim_profiles", "links", "app_scope_policy", "provenance"]),
        "$defs": {
            "VirtualModemIdentity": obj({
                "modem_id": {"type": "string", "minLength": 1},
                "imei": nullable({"type": "string", "pattern": "^[0-9]{15}$"}),
                "imeisv": nullable({"type": "string", "pattern": "^[0-9]{16}$"}),
                "meid": nullable({"type": "string"}),
                "radio_profile_ref": {"type": "string"}
            }, ["modem_id", "imei", "imeisv", "meid", "radio_profile_ref"]),
            "SimSlot": obj({
                "slot_id": {"type": "integer", "minimum": 0},
                "kind": {"enum": ["virtual_uicc", "virtual_euicc", "absent"]},
                "modem_id": nullable({"type": "string"}),
                "active_profile_id": nullable({"type": "string"}),
                "eid": nullable({"type": "string", "pattern": "^[0-9]{32}$"})
            }, ["slot_id", "kind", "modem_id", "active_profile_id", "eid"]),
            "VirtualSimProfile": obj({
                "profile_id": {"type": "string", "minLength": 1},
                "iccid": nullable({"type": "string"}),
                "imsi": nullable({"type": "string", "pattern": "^[0-9]{5,15}$"}),
                "msisdn": nullable({"type": "string"}),
                "mcc": nullable({"type": "string", "pattern": "^[0-9]{3}$"}),
                "mnc": nullable({"type": "string", "pattern": "^[0-9]{2,3}$"}),
                "operator_name": nullable({"type": "string"})
            }, ["profile_id", "iccid", "imsi", "msisdn", "mcc", "mnc", "operator_name"]),
            "LinkIdentity": obj({
                "interface_id": {"type": "string", "minLength": 1},
                "kind": {"enum": ["ethernet", "wifi", "bluetooth"]},
                "base_address": nullable({"type": "string", "pattern": "^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$"}),
                "policy": {"enum": ["stable_generated_virtual", "manual", "provider_managed"]}
            }, ["interface_id", "kind", "base_address", "policy"])
        },
        "x-semantic-constraints": [
            "Luhn validity and duplicate IMEI detection across modems and the instance registry.",
            "IMEISV first 14 digits match the associated IMEI base when both are present.",
            "No duplicate modem_id, slot_id, profile_id or interface_id; referenced IDs must exist.",
            "EID only exists for virtual_euicc; real eSIM remote provisioning is not implied.",
            "MCC/MNC preserve leading zeros; IMSI prefix matches metadata when specified.",
            "Subscription IDs are assigned by Android and are excluded from this editable source graph.",
            "No global SSAID, provider advertising ID, Google verdict or private attestation key in this bundle."
        ],
        "x-status": "design_only"
    }

    identity_part = json.loads((BASE / "parts/identity.json").read_text())
    telephony = next(s for s in identity_part["structures"] if s["id"] == "S11")
    detailed_names = {"HardwareIdentity", "VirtualModemIdentity", "SimSlot", "VirtualSimProfile", "LinkIdentity"}
    for record in telephony["records"]:
        if record["name"] in detailed_names:
            identity["$defs"][record["name"]] = identity_record_schema(record)
    assert detailed_names <= set(identity["$defs"])
    identity["properties"]["hardware"] = {"$ref": "#/$defs/HardwareIdentity"}
    identity["properties"]["model_ref"] = {"$ref": "#/$defs/VersionedArtifactRef"}
    identity["required"].append("model_ref")
    identity["$defs"]["VersionedArtifactRef"] = obj({
        "artifact_id": {"type": "string", "minLength": 1},
        "version": {"type": "string", "minLength": 1},
        "uri": {"type": "string", "minLength": 1},
        "sha256": {"type": "string", "pattern": "^[0-9a-f]{64}$"}
    }, ["artifact_id", "version", "uri", "sha256"])
    identity["$defs"]["CompiledArtifactRef"] = obj({
        "artifact": {"$ref": "#/$defs/VersionedArtifactRef"},
        "compiler_version": {"type": "string", "minLength": 1},
        "config_revision": positive
    }, ["artifact", "compiler_version", "config_revision"])
    identity["$defs"]["IdentityBundleRef"] = obj({
        "bundle_id": uuid, "instance_id": uuid, "identity_epoch": positive,
        "config_revision": positive, "artifact_ref": {"$ref": "#/$defs/CompiledArtifactRef"}
    }, ["bundle_id", "instance_id", "identity_epoch", "config_revision", "artifact_ref"])
    identity["x-semantic-constraints"][3] = "EID is a read-only alias from an eUICC provider binding; profiles on the same eUICC share that EID. Physical-SIM profiles have no EID. Remote provisioning is not implied."
    identity["x-contract-source"] = "architecture/parts/identity.json: S11 records; graph metadata in common-contracts.json"

    session = obj({"instance_id": uuid, "session_epoch": positive,
                   "boot_id": nullable(uuid), "config_revision": positive},
                  ["instance_id", "session_epoch", "boot_id", "config_revision"])
    protocol = {"$schema": DRAFT, "title": "AgentEnvelope protocol v1 draft",
                **obj({"protocol_major": {"const": 1}, "request_id": uuid,
                       "session": {"$ref": "#/$defs/SessionIdentity"},
                       "method": {"type": "string", "minLength": 1},
                       "deadline_monotonic_ns": {"type": "string", "pattern": "^[0-9]+$"},
                       "stream_sequence": nullable({"type": "integer", "minimum": 0}),
                       "payload": {"type": "object", "additionalProperties": True}},
                      ["protocol_major", "request_id", "session", "method", "deadline_monotonic_ns", "stream_sequence", "payload"]),
                "$defs": {"SessionIdentity": session}, "x-status": "design_only",
                "x-clock-rule": "Do not compare raw host and guest monotonic clocks without negotiated mapping.",
                "x-payload-coverage": "RPC-specific payloads are detailed in each structure; this envelope schema does not validate every RPC body."}

    example = {"schema_version": "0.1.0", "instance_id": "f7efed30-170d-4db4-8e3d-748395ced972",
               "name": "Liên Quân — M3 Pro — draft", "desired_revision": 1,
               "requirements": {"root_required": True, "process_memory_reader_required": True,
                                "same_guest_and_live_session_required": True},
               "identity_seed_ref": None,
               "profile_refs": [{"kind": "model", "id": "custom_profile", "version": None,
                                 "digest": None, "resolution_state": "unresolved"}],
               "configuration": example_configuration}
    write("contracts/instance-spec.schema.json", profile)
    write("contracts/telemetry.schema.json", telemetry)
    write("contracts/identity-bundle.schema.json", identity)
    write("contracts/agent-envelope.schema.json", protocol)
    write("examples/lienquan-m3pro.draft.json", example)
    print(json.dumps({"schemas": 4, "editable_settings": sum(len(s["properties"]) for s in editable.values()),
                      "observed_settings": sum(len(s["properties"]) for s in observed.values()),
                      "example": "examples/lienquan-m3pro.draft.json", "runtime_actions": 0}, ensure_ascii=False))


if __name__ == "__main__":
    generate()
