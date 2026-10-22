#!/usr/bin/env python3
"""Compare two real PerformanceProbe GPU runs without inferring host hardware."""

import argparse
import hashlib
import json
from pathlib import Path


LIMITS = (
    "max_texture_size", "max_cube_map_texture_size", "max_renderbuffer_size",
    "max_vertex_attribs", "max_combined_texture_image_units",
    "max_vertex_uniform_components", "max_fragment_uniform_components",
    "max_draw_buffers", "max_color_attachments", "max_viewport_dims",
    "num_extensions",
)
EGL_FIELDS = (
    "red_size", "green_size", "blue_size", "alpha_size", "depth_size",
    "stencil_size", "samples", "sample_buffers", "renderable_type", "surface_type",
)


def read_run(path, label, errors):
    raw = path.read_bytes()
    run = json.loads(raw)
    if run.get("status") != "complete" or run.get("mode") != "gpu":
        errors.append(f"{label}: expected a completed GPU run")
    if run.get("gl_error_count") != 0:
        errors.append(f"{label}: workload GL errors are missing or nonzero")
    gl = run.get("gl", {})
    for name in ("renderer", "vendor", "version"):
        if not isinstance(gl.get(name), str) or not gl[name]:
            errors.append(f"{label}: GL {name} was not observed")
    limits = gl.get("limits")
    if not isinstance(limits, dict):
        errors.append(f"{label}: numeric GLES limits were not measured")
        limits = {}
    if limits.get("query_errors") != []:
        errors.append(f"{label}: capability query errors are missing or nonempty")
    for name in LIMITS:
        value = limits.get(name)
        values = value if name == "max_viewport_dims" and isinstance(value, list) else [value]
        if name == "max_viewport_dims" and len(values) != 2:
            errors.append(f"{label}: invalid viewport dimensions")
        minimum = 0 if name == "num_extensions" else 1
        if any(type(item) is not int or item < minimum for item in values):
            errors.append(f"{label}: invalid or unavailable {name}")
    enumeration = gl.get("extension_enumeration")
    if not isinstance(enumeration, dict) or enumeration.get("errors") != []:
        errors.append(f"{label}: extension enumeration evidence is incomplete")
        enumeration = {}
    if enumeration.get("truncated") is not False:
        errors.append(f"{label}: extension enumeration may be truncated")
    if enumeration.get("attempted") is True:
        names = enumeration.get("values", [])
    else:
        names = gl.get("extensions", "").split()
    if not isinstance(names, list) or any(not isinstance(name, str) or not name for name in names):
        errors.append(f"{label}: invalid extension names")
        names = []
    extensions = sorted(set(names))
    if len(names) != len(extensions) or len(extensions) != limits.get("num_extensions"):
        errors.append(f"{label}: extension count does not match GL_NUM_EXTENSIONS")
    egl = run.get("egl_config", {})
    for name in EGL_FIELDS:
        if type(egl.get(name)) is not int:
            errors.append(f"{label}: EGL {name} was not measured")
    return run, gl, limits, extensions, egl, hashlib.sha256(raw).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("selected", type=Path)
    parser.add_argument("--expected-renderer", required=True)
    parser.add_argument("--expected-vendor", help="Omit to require the baseline vendor")
    args = parser.parse_args()
    errors = []
    baseline, bg, bl, be, bc, bh = read_run(args.baseline, "baseline", errors)
    selected, sg, sl, se, sc, sh = read_run(args.selected, "selected", errors)
    if (not baseline.get("run_id") or not selected.get("run_id")
            or baseline.get("run_id") == selected.get("run_id")):
        errors.append("Use two distinct run IDs")
    if args.expected_renderer == bg.get("renderer"):
        errors.append("Choose a model name distinct from baseline for this check")
    if sg.get("renderer") != args.expected_renderer:
        errors.append("Selected renderer does not match the requested model")
    expected_vendor = args.expected_vendor if args.expected_vendor is not None else bg.get("vendor")
    if not expected_vendor or sg.get("vendor") != expected_vendor:
        errors.append("Selected vendor does not match the expected vendor")
    if not bg.get("version") or bg.get("version") != sg.get("version"):
        errors.append("GL_VERSION changed or was not observed")
    if be != se:
        errors.append("GLES extension set changed")
    changed_limits = [name for name in LIMITS if bl.get(name) != sl.get(name)]
    changed_egl = [name for name in EGL_FIELDS if bc.get(name) != sc.get(name)]
    if changed_limits:
        errors.append("GLES limits changed: " + ", ".join(changed_limits))
    if changed_egl:
        errors.append("EGL configuration changed: " + ", ".join(changed_egl))
    print(json.dumps({
        "schema": "meomeoplayer.gpu-model-probe-comparison.v1",
        "status": "pass" if not errors else "fail",
        "baseline_sha256": bh, "selected_sha256": sh,
        "baseline_run_id": baseline.get("run_id"), "selected_run_id": selected.get("run_id"),
        "observed_renderer": sg.get("renderer"), "observed_vendor": sg.get("vendor"),
        "extension_count": len(se), "errors": errors,
        "scope": "Guest GLES identity, extension set, measured limits and EGL configuration only. "
                 "Requires separate Host GPU/backend, stability and performance evidence.",
    }, indent=2))
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
