#!/usr/bin/env python3
"""Analyze the guest GPU workload and the host presentation observation.

This is an offline, fail-closed analyzer.  It intentionally keeps two
acceptance questions separate:

* ``guest`` measures Android draw throughput and requires the complete,
  session-fenced workload.  The measured interval starts after warm-up; the
  warm-up is never included in the guest duration total.
* ``visible`` qualifies an actually visible Metal presentation window.  It
  uses UTC observer samples, presentation timestamp progress, and the
  workload's wall-clock intervals.  It does not turn draw callbacks or
  counters into an FPS claim and it does not claim physical scan-out.

The host gate permits the short, explicit transition between adjacent guest
workload runs (at most five seconds), because the host workload is a sequence
of runs.  A missing/stale/occluded sample during an otherwise qualified
interval breaks continuity.  A report is ``incomplete`` whenever the source
files are still growing or do not contain enough evidence; the analyzer never
promotes missing evidence to a pass.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
from pathlib import Path
import sys
from typing import Any, Iterable, Mapping, Sequence


SCHEMA = "meomeoplayer.gpu-stability-analysis.v1"
DEFAULT_VISIBLE_SECONDS = 900.0
DEFAULT_MAX_GAP_SECONDS = 5.0
SOFTWARE_RENDERER_MARKERS = ("swiftshader", "llvmpipe", "lavapipe", "software")


class AnalysisError(RuntimeError):
    """Raised for an unreadable or structurally invalid input file."""


def finite_number(value: Any) -> bool:
    return (
        isinstance(value, (int, float))
        and not isinstance(value, bool)
        and math.isfinite(float(value))
    )


def strict_nonnegative_int(value: Any) -> int | None:
    if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
        return value
    return None


def iso_timestamp(value: Any) -> dt.datetime | None:
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        return None
    return parsed.astimezone(dt.timezone.utc)


def iso_string(value: dt.datetime) -> str:
    return value.astimezone(dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")


def sha256(path: Path) -> str | None:
    try:
        digest = hashlib.sha256()
        with path.open("rb") as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(block)
        return digest.hexdigest()
    except OSError:
        return None


def source_record(path: Path) -> dict[str, Any]:
    result: dict[str, Any] = {"path": str(path), "exists": path.is_file()}
    if path.is_file():
        try:
            result["size_bytes"] = path.stat().st_size
        except OSError:
            result["size_bytes"] = None
        result["sha256"] = sha256(path)
    return result


def read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise AnalysisError(f"could not read JSON {path}: {error}") from error


def resolve_path(raw: Any, base: Path) -> Path | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    candidate = Path(raw).expanduser()
    if candidate.is_absolute():
        return candidate
    return base / candidate


def mapping(value: Any) -> Mapping[str, Any]:
    return value if isinstance(value, Mapping) else {}


def _value(raw: Mapping[str, Any], *names: str) -> Any:
    for name in names:
        if name in raw:
            return raw[name]
    return None


def _has_any(raw: Mapping[str, Any], *names: str) -> bool:
    return any(name in raw for name in names)


def _unique_reasons(reasons: Iterable[str]) -> list[str]:
    return list(dict.fromkeys(str(reason) for reason in reasons if reason))


def _status_for(reasons: Sequence[str], *, source_incomplete: bool, known_violation: bool = False) -> str:
    if known_violation:
        return "fail"
    if reasons or source_incomplete:
        return "incomplete"
    return "pass"


def load_run_records(workloads_path: Path, payload: Mapping[str, Any]) -> tuple[list[dict[str, Any]], list[str]]:
    """Load the report's inline records, falling back to run.json files.

    The top-level report is the authoritative ordering while it is being
    produced.  A fallback is useful for compact offline fixtures that only
    retain the per-run records.
    """
    errors: list[str] = []
    inline = payload.get("runs")
    records: list[dict[str, Any]] = []
    if isinstance(inline, list):
        for index, value in enumerate(inline, 1):
            if isinstance(value, Mapping):
                records.append(dict(value))
            else:
                errors.append(f"workloads.runs[{index - 1}] is not an object")
    elif inline is not None:
        errors.append("workloads.runs is not an array")
    if records:
        return records, errors

    run_root = workloads_path.parent / "workloads.runs"
    if not run_root.is_dir():
        errors.append("workloads.runs is missing or contains no records")
        return records, errors
    for path in sorted(run_root.glob("*/run.json")):
        try:
            value = read_json(path)
        except AnalysisError as error:
            errors.append(str(error))
            continue
        if isinstance(value, Mapping):
            record = dict(value)
            record.setdefault("_run_record_path", str(path))
            records.append(record)
        else:
            errors.append(f"run record {path} is not an object")
    if not records:
        errors.append("workloads.runs is missing or contains no records")
    return records, errors


def load_result(record: Mapping[str, Any], workloads_path: Path) -> tuple[Mapping[str, Any], list[str]]:
    result = record.get("result")
    if isinstance(result, Mapping):
        return result, []
    raw_path = resolve_path(record.get("raw_result_path"), workloads_path.parent)
    if raw_path is None or not raw_path.is_file():
        return {}, ["run result is missing (inline result and raw_result_path unavailable)"]
    try:
        value = read_json(raw_path)
    except AnalysisError as error:
        return {}, [str(error)]
    if not isinstance(value, Mapping):
        return {}, [f"run result {raw_path} is not an object"]
    return value, []


def renderer_is_apple_angle_metal(renderer: Any) -> bool:
    if not isinstance(renderer, str) or not renderer.strip():
        return False
    text = renderer.lower()
    return (
        "angle" in text
        and "metal" in text
        and "apple" in text
        and not any(marker in text for marker in SOFTWARE_RENDERER_MARKERS)
    )


def _duration_seconds(timing: Mapping[str, Any]) -> float | None:
    start = timing.get("start_system_nano")
    warmup_end = timing.get("warmup_end_system_nano")
    measured_end = timing.get("measured_end_system_nano")
    if not all(finite_number(value) for value in (start, warmup_end, measured_end)):
        return None
    measured = (float(measured_end) - float(warmup_end)) / 1_000_000_000.0
    return measured if measured >= 0 else None


def _warmup_seconds(timing: Mapping[str, Any]) -> float | None:
    start = timing.get("start_system_nano")
    warmup_end = timing.get("warmup_end_system_nano")
    if not all(finite_number(value) for value in (start, warmup_end)):
        return None
    duration = (float(warmup_end) - float(start)) / 1_000_000_000.0
    return duration if duration >= 0 else None


def _run_summary(
    record: Mapping[str, Any],
    result: Mapping[str, Any],
    result_errors: Sequence[str],
    report: Mapping[str, Any],
    repeat_index: int,
) -> dict[str, Any]:
    requested = mapping(report.get("requested"))
    session = mapping(report.get("session"))
    result_gl = mapping(result.get("gl"))
    result_timing = mapping(result.get("timing"))
    result_counts = mapping(result.get("counts"))
    result_scope = mapping(result.get("scope"))
    reasons: list[str] = list(result_errors)
    hard_reasons: list[str] = []

    record_status = record.get("status")
    if record_status != "complete":
        reasons.append(f"run status is {record_status!r}, expected 'complete'")
    if result.get("status") != "complete":
        reasons.append(f"worker result status is {result.get('status')!r}, expected 'complete'")

    run_epoch = record.get("session_epoch")
    run_boot = record.get("session_boot_id")
    expected_epoch = session.get("epoch")
    expected_boot = session.get("boot_id")
    if not isinstance(run_epoch, str) or not run_epoch:
        reasons.append("run session_epoch is missing")
    elif run_epoch != expected_epoch:
        hard_reasons.append("run session_epoch does not match workloads.session.epoch")
    if not isinstance(run_boot, str) or not run_boot:
        reasons.append("run session_boot_id is missing")
    elif run_boot != expected_boot:
        hard_reasons.append("run session_boot_id does not match workloads.session.boot_id")
    # Some runner revisions also persist the engine session id/PID and the
    # canonical executable.  These are optional in older run records, but a
    # present value must agree with the top-level fence; silently accepting a
    # mismatch would mix two engine instances into one workload.
    for run_key, top_key, label in (
        ("session_id", "session_id", "engine session id"),
        ("engine_session_id", "session_id", "engine session id"),
        ("engine_pid", "process_id", "engine pid"),
        ("engine_executable_path", "process_executable_path", "engine executable"),
    ):
        run_value = record.get(run_key)
        expected_value = session.get(top_key)
        if run_value is not None and expected_value is not None and run_value != expected_value:
            hard_reasons.append(f"run {label} does not match workloads.session.{top_key}")

    renderer = result_gl.get("renderer")
    if not renderer_is_apple_angle_metal(renderer):
        hard_reasons.append("renderer is not the Apple ANGLE Metal renderer")
    if isinstance(renderer, str) and any(marker in renderer.lower() for marker in SOFTWARE_RENDERER_MARKERS):
        hard_reasons.append("software renderer marker is present")

    gl_error_count = result.get("gl_error_count")
    if strict_nonnegative_int(gl_error_count) is None:
        reasons.append("result.gl_error_count is missing or malformed")
    elif gl_error_count != 0:
        hard_reasons.append(f"GL error count is {gl_error_count}, expected 0")
    gl_details = result.get("gl_error_details")
    if gl_details is not None and not isinstance(gl_details, list):
        reasons.append("result.gl_error_details is malformed")
    elif isinstance(gl_details, list) and gl_details:
        hard_reasons.append("GL error details are non-empty")

    async_only = requested.get("async_only") is True
    finish_each_frame = record.get("finish_each_frame")
    if async_only and finish_each_frame is not False:
        hard_reasons.append("async-only workload has finish_each_frame enabled or missing")
    if result.get("finish_each_frame") is not False:
        hard_reasons.append("worker result does not prove finish_each_frame=false")
    draw_completion_measured = result_counts.get("draw_completion_measured")
    if async_only and strict_nonnegative_int(draw_completion_measured) is None:
        reasons.append("async-only result is missing draw_completion_measured")
    elif async_only and draw_completion_measured != 0:
        hard_reasons.append("async-only result contains measured draw completion/glFinish samples")
    if async_only and result_scope.get("draw_completion_is_async") is True:
        # This field is optional; when present it is useful evidence but not a
        # substitute for the explicit finish_each_frame/count checks above.
        pass

    measured_seconds = _duration_seconds(result_timing)
    warmup_seconds = _warmup_seconds(result_timing)
    if measured_seconds is None:
        reasons.append("result timing does not contain a valid measured interval")
    if warmup_seconds is None:
        reasons.append("result timing does not contain a valid warm-up interval")
    requested_duration_seconds = requested.get("duration_seconds")
    if not finite_number(requested_duration_seconds) or float(requested_duration_seconds) <= 0:
        reasons.append("workloads.requested.duration_seconds is missing or invalid")
        requested_duration_seconds = None
    requested_warmup_seconds = requested.get("warmup_seconds")
    if not finite_number(requested_warmup_seconds) or float(requested_warmup_seconds) < 0:
        requested_warmup_seconds = None
    if measured_seconds is not None and requested_duration_seconds is not None:
        tolerance = max(0.5, float(requested_duration_seconds) * 0.005)
        if measured_seconds + tolerance < float(requested_duration_seconds):
            hard_reasons.append(
                f"measured interval is {measured_seconds:.3f}s, below requested {float(requested_duration_seconds):.3f}s"
            )
    if warmup_seconds is not None and requested_warmup_seconds is not None:
        tolerance = max(0.1, float(requested_warmup_seconds) * 0.1)
        if warmup_seconds + tolerance < float(requested_warmup_seconds):
            hard_reasons.append(
                f"warm-up interval is {warmup_seconds:.3f}s, below requested {float(requested_warmup_seconds):.3f}s"
            )
    if result_scope.get("warmup_arrays_separate") is not True:
        reasons.append("result.scope.warmup_arrays_separate is not true")

    measured_count = strict_nonnegative_int(result_counts.get("draw_submission_measured"))
    if measured_count is None:
        measured_count = strict_nonnegative_int(result_counts.get("draw_entry_measured"))
    if measured_count is None:
        reasons.append("measured draw count is missing")
    throughput = None
    if measured_count is not None and measured_seconds and measured_seconds > 0:
        throughput = measured_count / measured_seconds

    started = iso_timestamp(record.get("started_at_utc"))
    finished = iso_timestamp(record.get("finished_at_utc"))
    if started is None or finished is None or finished <= started:
        reasons.append("run started_at_utc/finished_at_utc interval is missing or invalid")
    if started is not None and finished is not None and finished <= started:
        hard_reasons.append("run wall-clock interval is non-positive")

    run_reasons = _unique_reasons(reasons + hard_reasons)
    return {
        "repeat": record.get("repeat", repeat_index),
        "run_id": record.get("run_id"),
        "status": "pass" if not run_reasons else "fail",
        "record_status": record_status,
        "started_at_utc": iso_string(started) if started else None,
        "finished_at_utc": iso_string(finished) if finished else None,
        "active_interval_seconds": (finished - started).total_seconds() if started and finished else None,
        "session_epoch": run_epoch,
        "session_boot_id": run_boot,
        "engine_identity": record.get("engine_session_id", record.get("session_id", run_epoch)),
        "renderer": renderer,
        "gl_error_count": gl_error_count,
        "finish_each_frame": finish_each_frame,
        "measured_duration_seconds": measured_seconds,
        "warmup_duration_seconds": warmup_seconds,
        "requested_duration_seconds": requested_duration_seconds,
        "requested_warmup_seconds": requested_warmup_seconds,
        "draw_submission_measured": measured_count,
        "draw_submission_throughput_per_second": throughput,
        "failure_reasons": run_reasons,
        "hard_failure_reasons": _unique_reasons(hard_reasons),
        "_started": started,
        "_finished": finished,
        "_valid_for_active_window": not run_reasons,
    }


def analyze_guest(payload: Mapping[str, Any], workloads_path: Path) -> dict[str, Any]:
    records, load_errors = load_run_records(workloads_path, payload)
    summaries: list[dict[str, Any]] = []
    for index, record in enumerate(records, 1):
        result, result_errors = load_result(record, workloads_path)
        summaries.append(_run_summary(record, result, result_errors, payload, index))

    requested = mapping(payload.get("requested"))
    session = mapping(payload.get("session"))
    expected_repeats = strict_nonnegative_int(requested.get("repeats"))
    expected_repeats = expected_repeats if expected_repeats is not None else 0
    requested_duration = float(requested.get("duration_seconds")) if finite_number(requested.get("duration_seconds")) else None
    required_measured = expected_repeats * requested_duration if requested_duration is not None else None
    complete_summaries = [summary for summary in summaries if summary["status"] == "pass"]
    measured_total = sum(
        float(summary["measured_duration_seconds"])
        for summary in complete_summaries
        if finite_number(summary.get("measured_duration_seconds"))
    )
    reasons: list[str] = list(load_errors)
    source_incomplete = bool(load_errors)
    hard_reasons: list[str] = []
    if payload.get("status") != "complete":
        source_incomplete = True
        reasons.append(f"workloads report status is {payload.get('status')!r}, expected 'complete'")
    outcome = mapping(payload.get("outcome"))
    if outcome.get("measurements_completed") is not True:
        source_incomplete = True
        reasons.append("workloads.outcome.measurements_completed is not true")
    if outcome.get("session_constant") is not True:
        source_incomplete = True
        reasons.append("workloads.outcome.session_constant is not true")
    if expected_repeats <= 0:
        source_incomplete = True
        reasons.append("requested repeat count is missing or zero")
    if len(summaries) < expected_repeats:
        source_incomplete = True
        reasons.append(f"only {len(summaries)} run record(s) are present; {expected_repeats} required")
    if len(summaries) > expected_repeats:
        hard_reasons.append(f"{len(summaries)} run record(s) exceed requested repeat count {expected_repeats}")

    repeats = [summary.get("repeat") for summary in summaries]
    if len(set(repeats)) != len(repeats):
        hard_reasons.append("run repeat identifiers are duplicated")
    if expected_repeats and set(repeats) != set(range(1, expected_repeats + 1)):
        source_incomplete = True
        reasons.append("run repeat identifiers do not cover every requested repeat")

    invalid_complete = [summary for summary in summaries if summary["status"] == "fail"]
    for summary in invalid_complete:
        # A present, completed run with a known graphics/identity violation is
        # a failure.  Missing fields in a partial run remain incomplete.
        if summary.get("record_status") == "complete" and summary.get("hard_failure_reasons"):
            hard_reasons.extend(summary["hard_failure_reasons"])
        else:
            source_incomplete = True
            reasons.extend(
                f"repeat {summary.get('repeat')}: {reason}"
                for reason in summary.get("failure_reasons", [])
            )

    if required_measured is None:
        source_incomplete = True
        reasons.append("cannot compute requested measured duration")
    elif measured_total + max(0.5, required_measured * 0.005) < required_measured:
        source_incomplete = True
        reasons.append(
            f"measured duration totals {measured_total:.3f}s; {required_measured:.3f}s required"
        )

    top_epoch = session.get("epoch")
    top_boot = session.get("boot_id")
    if not isinstance(top_epoch, str) or not top_epoch:
        source_incomplete = True
        reasons.append("workloads.session.epoch is missing")
    if not isinstance(top_boot, str) or not top_boot:
        source_incomplete = True
        reasons.append("workloads.session.boot_id is missing")

    status = "pass"
    if hard_reasons:
        status = "fail"
    elif source_incomplete or reasons:
        status = "incomplete"

    return {
        "status": status,
        "report_status": payload.get("status"),
        "expected_repeats": expected_repeats,
        "recorded_repeats": len(summaries),
        "requested_measured_duration_seconds": required_measured,
        "measured_duration_seconds": measured_total,
        "warmup_excluded_from_measured_duration": True,
        "session": {
            "epoch": top_epoch,
            "boot_id": top_boot,
            "engine_identity": session.get("session_id", top_epoch),
            "engine_pid": session.get("process_id"),
            "engine_executable_path": session.get("process_executable_path"),
            "all_complete_run_identities_match": not any(
                summary.get("hard_failure_reasons") and any(
                    "session_" in reason for reason in summary.get("hard_failure_reasons", [])
                )
                for summary in summaries
            ),
        },
        "draw_throughput_scope": "Android GL draw submission/entry throughput only; not presentation, game FPS, or physical scan-out",
        "runs": [
            {
                key: value
                for key, value in summary.items()
                if not key.startswith("_")
            }
            for summary in summaries
        ],
        "valid_active_intervals": [
            {
                "repeat": summary.get("repeat"),
                "run_id": summary.get("run_id"),
                "start_utc": summary.get("started_at_utc"),
                "end_utc": summary.get("finished_at_utc"),
            }
            for summary in summaries
            if summary.get("_valid_for_active_window")
        ],
        "failure_reasons": _unique_reasons(reasons + hard_reasons),
        "_summaries": summaries,
    }


PRESENTED_ARRAY_FIELDS = (
    "newPresentedTimestamps", "new_presented_timestamps", "newPresentedTimes", "new_presented_times",
    "recentPresentedTimes", "recent_presented_times", "recentPresentedTimestamps", "recent_presented_timestamps",
    "presentedTimestamps", "presented_timestamps", "presentedTimes", "presented_times",
)
UNIQUE_PRESENTED_ARRAY_FIELDS = (
    "newUniqueContentPresentedTimestamps", "new_unique_content_presented_timestamps",
    "newUniqueContentPresentedTimes", "new_unique_content_presented_times",
    "recentUniqueContentPresentedTimes", "recent_unique_content_presented_times",
    "recentUniqueContentPresentedTimestamps", "recent_unique_content_presented_timestamps",
    "uniqueContentPresentedTimes", "unique_content_presented_times",
    "uniqueContentPresentedTimestamps", "unique_content_presented_timestamps",
)


def _numeric_array(raw: Mapping[str, Any], fields: Sequence[str], label: str, reasons: list[str]) -> tuple[list[float], bool]:
    values: list[float] = []
    present = False
    for field in fields:
        if field not in raw:
            continue
        present = True
        candidate = raw[field]
        if not isinstance(candidate, list):
            reasons.append(f"{label} field {field} is not an array")
            continue
        for value in candidate:
            if not finite_number(value) or float(value) < 0:
                reasons.append(f"{label} field {field} contains a malformed value")
                continue
            values.append(float(value))
    return values, present


def load_host_rows(host_path: Path) -> tuple[list[dict[str, Any]], list[str]]:
    try:
        lines = host_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError) as error:
        return [], [f"could not read host observations: {error}"]
    rows: list[dict[str, Any]] = []
    errors: list[str] = []
    for line_number, line in enumerate(lines, 1):
        if not line.strip():
            continue
        try:
            value = json.loads(line)
        except json.JSONDecodeError as error:
            errors.append(f"host observation line {line_number} is invalid JSON: {error}")
            continue
        if not isinstance(value, Mapping):
            errors.append(f"host observation line {line_number} is not an object")
            continue
        rows.append({"_line": line_number, **dict(value)})
    return rows, errors


def _host_row(
    row: Mapping[str, Any],
    previous: Mapping[str, Any] | None,
    *,
    max_stale_seconds: float = DEFAULT_MAX_GAP_SECONDS,
) -> dict[str, Any]:
    metal = mapping(row.get("metal"))
    surface = mapping(row.get("surface"))
    reasons: list[str] = []
    hard_reasons: list[str] = []
    timestamp = iso_timestamp(row.get("utc"))
    if timestamp is None:
        reasons.append("utc timestamp is missing or invalid")
    if row.get("session_constant") is not True:
        hard_reasons.append("session_constant is not true")
    if not metal:
        reasons.append("metal metrics are missing")
    if not surface:
        reasons.append("surface metrics are missing")

    def required_bool(name: str, expected: bool) -> None:
        value = metal.get(name)
        if not isinstance(value, bool):
            reasons.append(f"metal.{name} is missing or malformed")
        elif value is not expected:
            hard_reasons.append(f"metal.{name} is {value!r}, expected {expected!r}")

    def required_counter(name: str, *, expected: int | None = None) -> int | None:
        value = strict_nonnegative_int(metal.get(name))
        if value is None:
            reasons.append(f"metal.{name} is missing or malformed")
        elif expected is not None and value != expected:
            hard_reasons.append(f"metal.{name} is {value}, expected {expected}")
        return value

    cpu_copied = required_counter("cpuPixelBytesCopied", expected=0)
    metal_errors = required_counter("errors", expected=0)
    for field, expected in (
        ("drawableUnavailable", 0),
        ("renderPassDescriptorUnavailable", 0),
        ("drawRetryExhausted", 0),
    ):
        required_counter(field, expected=expected)
    surface_errors = strict_nonnegative_int(surface.get("errors"))
    if surface_errors is None:
        reasons.append("surface.errors is missing or malformed")
    elif surface_errors != 0:
        hard_reasons.append(f"surface.errors is {surface_errors}, expected 0")
    acknowledgements = strict_nonnegative_int(surface.get("acknowledgementFailures"))
    if acknowledgements is None:
        reasons.append("surface.acknowledgementFailures is missing or malformed")
    elif acknowledgements != 0:
        hard_reasons.append(f"surface.acknowledgementFailures is {acknowledgements}, expected 0")
    for name, expected in (
        ("applicationVisible", True),
        ("windowVisible", True),
        ("windowOcclusionVisible", True),
        ("windowMiniaturized", False),
        ("windowInLiveResize", False),
        ("viewHidden", False),
        ("visibleRectEmpty", False),
    ):
        required_bool(name, expected)

    visibility = metal.get("presentationVisibility")
    if not isinstance(visibility, str):
        reasons.append("metal.presentationVisibility is missing or malformed")
    elif visibility != "visible":
        hard_reasons.append(f"presentation visibility is {visibility!r}, expected 'visible'")

    generated_at = metal.get("generatedAt")
    surface_generated_at = surface.get("generatedAt")
    if not finite_number(generated_at):
        reasons.append("metal.generatedAt is missing or malformed")
    if not finite_number(surface_generated_at):
        reasons.append("surface.generatedAt is missing or malformed")

    generation = metal.get("generation")
    if strict_nonnegative_int(generation) is None:
        reasons.append("metal.generation is missing or malformed")
    if previous is not None:
        previous_metal = mapping(previous.get("_metal"))
        previous_generation = previous_metal.get("generation")
        if strict_nonnegative_int(generation) is not None and strict_nonnegative_int(previous_generation) is not None:
            if generation != previous_generation:
                hard_reasons.append("metal presentation generation changed/reset")
        for field in ("generatedAt",):
            if finite_number(generated_at) and finite_number(previous_metal.get(field)) and float(generated_at) < float(previous_metal[field]):
                hard_reasons.append(f"metal.{field} moved backwards")
        previous_surface = mapping(previous.get("_surface"))
        if finite_number(surface_generated_at) and finite_number(previous_surface.get("generatedAt")) and float(surface_generated_at) < float(previous_surface["generatedAt"]):
            hard_reasons.append("surface.generatedAt moved backwards")
    metal_unchanged_since = timestamp
    surface_unchanged_since = timestamp
    if previous is not None and timestamp is not None:
        previous_metal = mapping(previous.get("_metal"))
        previous_surface = mapping(previous.get("_surface"))
        previous_metal_since = previous.get("_metal_generated_unchanged_since")
        previous_surface_since = previous.get("_surface_generated_unchanged_since")
        if finite_number(generated_at) and generated_at == previous_metal.get("generatedAt"):
            if isinstance(previous_metal_since, dt.datetime):
                metal_unchanged_since = previous_metal_since
            if isinstance(metal_unchanged_since, dt.datetime) and (timestamp - metal_unchanged_since).total_seconds() > max_stale_seconds:
                hard_reasons.append(
                    f"metal.generatedAt stayed unchanged for {(timestamp - metal_unchanged_since).total_seconds():.3f}s (stale metrics)"
                )
        if finite_number(surface_generated_at) and surface_generated_at == previous_surface.get("generatedAt"):
            if isinstance(previous_surface_since, dt.datetime):
                surface_unchanged_since = previous_surface_since
            if isinstance(surface_unchanged_since, dt.datetime) and (timestamp - surface_unchanged_since).total_seconds() > max_stale_seconds:
                hard_reasons.append(
                    f"surface.generatedAt stayed unchanged for {(timestamp - surface_unchanged_since).total_seconds():.3f}s (stale metrics)"
                )

    presented, presented_present = _numeric_array(metal, PRESENTED_ARRAY_FIELDS, "presented timestamp", reasons)
    unique_presented, unique_presented_present = _numeric_array(metal, UNIQUE_PRESENTED_ARRAY_FIELDS, "unique presented timestamp", reasons)
    last_presented = _value(metal, "lastPresentedTime", "last_presented_time", "presentedTime", "presented_time")
    if last_presented is not None:
        if not finite_number(last_presented) or float(last_presented) < 0:
            reasons.append("last presented timestamp is malformed")
        else:
            presented.append(float(last_presented))
            presented_present = True
    if not presented_present and not unique_presented_present:
        reasons.append("presentation timestamp telemetry is missing")

    previous_max = previous.get("_presentation_max") if previous else None
    all_positive = sorted({value for value in presented + unique_presented if value > 0})
    current_max = max(all_positive) if all_positive else None
    if previous_max is not None and current_max is not None and current_max < float(previous_max):
        hard_reasons.append("presentation timestamp window moved backwards/reset")
    progress = (
        current_max is not None
        and (previous_max is None or current_max > float(previous_max))
    )

    # Scalar presentation counters are retained as a diagnostic only.  They
    # are checked for reset, but never serve as positive progress evidence;
    # their reset has caused false continuity claims in older observers.
    counters: dict[str, int | None] = {}
    previous_counters = mapping(previous.get("_counters")) if previous else {}
    for name in ("presented", "uniqueContentPresented"):
        if name in metal:
            value = strict_nonnegative_int(metal.get(name))
            counters[name] = value
            if value is None:
                reasons.append(f"metal.{name} is malformed")
            elif isinstance(previous_counters.get(name), int) and value < previous_counters[name]:
                hard_reasons.append(f"metal.{name} counter reset/decreased")

    all_reasons = _unique_reasons(reasons + hard_reasons)
    return {
        "line": row.get("_line"),
        "utc": iso_string(timestamp) if timestamp else None,
        "timestamp": timestamp,
        "session_constant": row.get("session_constant"),
        "presentation_visibility": visibility,
        "metrics_valid": not all_reasons,
        "visible": not reasons and visibility == "visible" and not hard_reasons,
        "progress": progress,
        "progress_max": current_max,
        "progress_method": "positive presentation timestamp advancement" if progress else None,
        "failure_reasons": all_reasons,
        "hard_failure_reasons": _unique_reasons(hard_reasons),
        "_presentation_max": current_max if current_max is not None else previous_max,
        "_counters": counters,
        "_metal": dict(metal),
        "_surface": dict(surface),
        "_metal_generated_unchanged_since": metal_unchanged_since,
        "_surface_generated_unchanged_since": surface_unchanged_since,
        "_timestamp_fields_present": presented_present or unique_presented_present,
        "_cpu_pixel_bytes_copied": cpu_copied,
        "_metal_errors": metal_errors,
        "_surface_errors": surface_errors,
        "_surface_acknowledgement_failures": acknowledgements,
    }


def merge_active_intervals(
    intervals: Sequence[Mapping[str, Any]], max_gap_seconds: float,
) -> tuple[list[dict[str, Any]], list[float]]:
    parsed: list[tuple[dt.datetime, dt.datetime, Any]] = []
    for interval in intervals:
        start = iso_timestamp(interval.get("start_utc"))
        end = iso_timestamp(interval.get("end_utc"))
        if start is None or end is None or end <= start:
            continue
        parsed.append((start, end, interval.get("repeat")))
    parsed.sort(key=lambda item: item[0])
    merged: list[dict[str, Any]] = []
    allowlisted_gaps: list[float] = []
    for start, end, repeat in parsed:
        if not merged:
            merged.append({"start": start, "end": end, "repeats": [repeat], "parts": [(start, end)]})
            continue
        current = merged[-1]
        gap = (start - current["end"]).total_seconds()
        if gap <= max_gap_seconds:
            if gap > 0:
                allowlisted_gaps.append(gap)
            current["end"] = max(current["end"], end)
            current["repeats"].append(repeat)
            current["parts"].append((start, end))
        else:
            merged.append({"start": start, "end": end, "repeats": [repeat], "parts": [(start, end)]})
    return merged, allowlisted_gaps


def _row_in_interval(timestamp: dt.datetime, interval: Mapping[str, Any]) -> bool:
    return interval["start"] <= timestamp <= interval["end"]


def _row_in_active_part(timestamp: dt.datetime, interval: Mapping[str, Any]) -> bool:
    parts = interval.get("parts")
    if not isinstance(parts, list):
        return _row_in_interval(timestamp, interval)
    return any(start <= timestamp <= end for start, end in parts)


def _visible_sequences_for_interval(
    rows: Sequence[dict[str, Any]],
    interval: Mapping[str, Any],
    max_gap_seconds: float,
) -> list[dict[str, Any]]:
    candidates = [
        row for row in rows
        if row.get("timestamp") is not None and _row_in_active_part(row["timestamp"], interval)
    ]
    candidates.sort(key=lambda row: row["timestamp"])
    sequences: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    last_row_time: dt.datetime | None = None
    last_progress_time: dt.datetime | None = None

    def close() -> None:
        nonlocal current
        if current is None:
            return
        current["end_utc"] = iso_string(current["end"])
        current["span_seconds"] = (current["end"] - current["start"]).total_seconds()
        current["coverage_seconds"] = current["span_seconds"]
        sequences.append(current)
        current = None

    for row in candidates:
        timestamp = row["timestamp"]
        if not row.get("visible"):
            close()
            last_row_time = None
            last_progress_time = None
            continue
        if last_row_time is not None and (timestamp - last_row_time).total_seconds() > max_gap_seconds:
            close()
            last_progress_time = None
        if row.get("progress"):
            last_progress_time = timestamp
        if last_progress_time is None or (timestamp - last_progress_time).total_seconds() > max_gap_seconds:
            close()
            last_row_time = None
            last_progress_time = None
            continue
        if current is None:
            current = {
                "start": timestamp,
                "end": timestamp,
                "start_utc": iso_string(timestamp),
                "sample_count": 0,
                "progress_sample_count": 0,
                "repeats": list(interval.get("repeats", [])),
                "max_progress_gap_seconds": 0.0,
            }
        elif last_row_time is not None:
            current["max_progress_gap_seconds"] = max(
                float(current["max_progress_gap_seconds"]),
                (timestamp - last_row_time).total_seconds(),
            )
        current["end"] = timestamp
        current["sample_count"] += 1
        if row.get("progress"):
            current["progress_sample_count"] += 1
        last_row_time = timestamp
    close()
    return sequences


def analyze_visible(
    guest: Mapping[str, Any],
    host_rows: Sequence[Mapping[str, Any]],
    host_errors: Sequence[str],
    *,
    required_seconds: float = DEFAULT_VISIBLE_SECONDS,
    max_gap_seconds: float = DEFAULT_MAX_GAP_SECONDS,
) -> dict[str, Any]:
    reasons: list[str] = list(host_errors)
    hard_reasons: list[str] = []
    normalized: list[dict[str, Any]] = []
    previous: dict[str, Any] | None = None
    previous_timestamp: dt.datetime | None = None
    for row in host_rows:
        normalized_row = _host_row(row, previous, max_stale_seconds=max_gap_seconds)
        timestamp = normalized_row.get("timestamp")
        if timestamp is not None and previous_timestamp is not None and timestamp <= previous_timestamp:
            hard_reasons.append("host observation UTC timestamps are not strictly increasing")
        if timestamp is not None:
            previous_timestamp = timestamp
        normalized.append(normalized_row)
        previous = normalized_row

    valid_intervals = guest.get("valid_active_intervals") if isinstance(guest.get("valid_active_intervals"), list) else []
    merged, allowlisted_gaps = merge_active_intervals(valid_intervals, max_gap_seconds)
    sequences: list[dict[str, Any]] = []
    for interval in merged:
        sequences.extend(_visible_sequences_for_interval(normalized, interval, max_gap_seconds))
    sequences.sort(key=lambda sequence: float(sequence.get("span_seconds", 0.0)), reverse=True)
    longest = float(sequences[0]["span_seconds"]) if sequences else 0.0

    if guest.get("status") != "pass":
        reasons.append("guest measured workload gate is not a pass")
    if not valid_intervals:
        reasons.append("no complete, valid guest active interval is available")
    if not merged:
        reasons.append("host observation cannot be compared with an active workload window")
    if not normalized:
        reasons.append("host observation file contains no rows")
    if longest < required_seconds:
        reasons.append(
            f"longest visible active sequence is {longest:.3f}s; {required_seconds:.3f}s required"
        )
    if any(
        row.get("hard_failure_reasons")
        for row in normalized
        if row.get("timestamp") is not None
    ):
        # Keep the detailed rows below, but do not hide an explicit reset or
        # error in the selected source.  The status remains incomplete when
        # another clean 900-second sequence is unavailable.
        reasons.append("host observations contain one or more invalid/occluded metric rows")
    for row in normalized:
        line = row.get("line")
        for reason in row.get("failure_reasons", []):
            reasons.append(f"host line {line}: {reason}")

    if guest.get("status") == "pass" and longest >= required_seconds and not hard_reasons:
        status = "pass"
    elif hard_reasons:
        status = "fail"
    else:
        status = "incomplete"

    return {
        "status": status,
        "required_visible_seconds": required_seconds,
        "max_allowed_observation_or_stall_gap_seconds": max_gap_seconds,
        "observation_count": len(normalized),
        "host_parse_error_count": len(host_errors),
        "active_window_count": len(merged),
        "allowlisted_inter_run_gap_seconds": allowlisted_gaps,
        "longest_visible_active_sequence_seconds": longest,
        "presented_progress_scope": "positive Metal presentation timestamp advancement while the window is visible; not physical scan-out or guest/game FPS",
        "sequences": [
            {
                key: value
                for key, value in sequence.items()
                if key not in {"start", "end"}
            }
            for sequence in sequences
        ],
        "active_windows": [
            {
                "start_utc": iso_string(interval["start"]),
                "end_utc": iso_string(interval["end"]),
                "repeats": interval["repeats"],
            }
            for interval in merged
        ],
        "failure_reasons": _unique_reasons(reasons + hard_reasons),
        "_normalized_rows": normalized,
    }


def analyze(
    workloads_path: Path,
    host_observations_path: Path,
    *,
    visible_seconds: float = DEFAULT_VISIBLE_SECONDS,
    max_gap_seconds: float = DEFAULT_MAX_GAP_SECONDS,
) -> dict[str, Any]:
    payload = read_json(workloads_path)
    if not isinstance(payload, Mapping):
        raise AnalysisError("workloads report is not a JSON object")
    host_rows, host_errors = load_host_rows(host_observations_path)
    guest = analyze_guest(payload, workloads_path)
    visible = analyze_visible(
        guest,
        host_rows,
        host_errors,
        required_seconds=visible_seconds,
        max_gap_seconds=max_gap_seconds,
    )
    overall = "pass" if guest["status"] == "pass" and visible["status"] == "pass" else (
        "fail" if guest["status"] == "fail" or visible["status"] == "fail" else "incomplete"
    )
    report = {
        "schema": SCHEMA,
        "status": overall,
        "generated_at_utc": iso_string(dt.datetime.now(dt.timezone.utc)),
        "sources": {
            "workloads": source_record(workloads_path),
            "host_observations": source_record(host_observations_path),
        },
        "guest_gate": {key: value for key, value in guest.items() if key != "_summaries"},
        "visible_gate": {key: value for key, value in visible.items() if key != "_normalized_rows"},
        "limits": [
            "Guest draw throughput is callback/submission evidence, not a presentation or scan-out rate.",
            "Host presentation timestamps are a Metal drawable boundary and do not prove photons or physical display scan-out.",
            "An incomplete source remains incomplete until the owner records the full workload and visibility window.",
        ],
    }
    return report


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--workloads-json", required=True, type=Path, help="path to workloads.json")
    parser.add_argument("--host-observations", required=True, type=Path, help="path to host-observations.jsonl")
    parser.add_argument("--output", type=Path, help="write the JSON report to this path")
    parser.add_argument("--visible-seconds", type=float, default=DEFAULT_VISIBLE_SECONDS)
    parser.add_argument("--max-gap-seconds", type=float, default=DEFAULT_MAX_GAP_SECONDS)
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)
    if args.visible_seconds <= 0 or args.max_gap_seconds <= 0:
        parser.error("--visible-seconds and --max-gap-seconds must be positive")
    try:
        report = analyze(
            args.workloads_json,
            args.host_observations,
            visible_seconds=args.visible_seconds,
            max_gap_seconds=args.max_gap_seconds,
        )
    except AnalysisError as error:
        print(json.dumps({"schema": SCHEMA, "status": "incomplete", "error": str(error)}, indent=2), file=sys.stderr)
        return 2
    rendered = json.dumps(report, indent=2, ensure_ascii=False, sort_keys=True) + "\n"
    if args.output:
        try:
            args.output.parent.mkdir(parents=True, exist_ok=True)
            args.output.write_text(rendered, encoding="utf-8")
        except OSError as error:
            print(f"could not write {args.output}: {error}", file=sys.stderr)
            return 2
    else:
        print(rendered, end="")
    print(json.dumps({"status": report["status"], "guest": report["guest_gate"]["status"], "visible": report["visible_gate"]["status"]}, ensure_ascii=False), file=sys.stderr)
    return 0 if report["status"] == "pass" else 1


if __name__ == "__main__":
    raise SystemExit(main())
