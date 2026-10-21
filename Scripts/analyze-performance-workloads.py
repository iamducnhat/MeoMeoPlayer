#!/usr/bin/env python3
"""Aggregate the owned Android and native performance workload evidence.

This tool is deliberately an analysis pass, not a benchmark runner.  It reads
the raw sample arrays copied by ``run-performance-workloads.py`` and the raw
timing arrays emitted by ``NativeMetalReference``.  Percentiles are recomputed
from those arrays; a mean of per-run percentiles is never used as an aggregate
measurement.

The output keeps the measurement boundaries explicit:

* Android ``FrameMetrics`` are window callback metrics.  They are not treated
  as GLES/SurfaceView presented-frame measurements.
* Android Choreographer callbacks are reported as callback cadence only, never
  as an FPS claim.
* ``glFinish`` draw completion is a driver/queue wall interval.  It is kept
  separate from native Metal's GPU timer interval and from asynchronous draw
  submission.
* the input-response file is software RuntimeBridge touch-to-copied-pixel
  latency with an additional screenshot observer; it excludes physical input
  and Mac scan-out.

The default root is the dated, outside-workspace evidence directory.  The
script does not contact ADB, start applications, or mutate benchmark data.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import html
import json
import math
import os
from pathlib import Path
import re
import statistics
import sys
from typing import Any, Iterable, Mapping, Sequence


SCHEMA = "meomeoplayer.performance-analysis.v1"
DEFAULT_ROOT = Path(os.path.expanduser(
    "~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019"
))


class AnalysisError(RuntimeError):
    pass


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds").replace(
        "+00:00", "Z"
    )


def finite_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def number_list(values: Any) -> list[float]:
    if not isinstance(values, list):
        return []
    return [float(value) for value in values if finite_number(value)]


def percentile(values: Sequence[float], fraction: float) -> float | None:
    if not values:
        return None
    ordered = sorted(float(value) for value in values)
    position = (len(ordered) - 1) * fraction
    lower = int(math.floor(position))
    upper = int(math.ceil(position))
    if lower == upper:
        return ordered[lower]
    return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - lower)


def stats(values: Iterable[float], unit: str) -> dict[str, Any]:
    numbers = [float(value) for value in values if finite_number(value)]
    if not numbers:
        return {"count": 0, "unit": unit, "min": None, "p50": None, "p95": None,
                "p99": None, "max": None, "mean": None, "range": None}
    return {
        "count": len(numbers),
        "unit": unit,
        "min": min(numbers),
        "p50": percentile(numbers, 0.50),
        "p95": percentile(numbers, 0.95),
        "p99": percentile(numbers, 0.99),
        "max": max(numbers),
        "mean": statistics.fmean(numbers),
        "range": {"min": min(numbers), "max": max(numbers)},
    }


def ratio(numerator: Any, denominator: Any) -> float | None:
    if not finite_number(numerator) or not finite_number(denominator) or float(denominator) == 0:
        return None
    return float(numerator) / float(denominator)


def read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise AnalysisError(f"could not read JSON: {path}: {error}") from error


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def source_record(path: Path, root: Path) -> dict[str, Any]:
    try:
        size = path.stat().st_size
    except OSError:
        size = None
    record: dict[str, Any] = {"path": str(path), "exists": path.is_file(), "size_bytes": size}
    try:
        record["relative_path"] = str(path.relative_to(root))
    except ValueError:
        pass
    if path.is_file():
        try:
            record["sha256"] = sha256(path)
        except OSError:
            record["sha256"] = None
    return record


def resolve_path(raw: Any, base: Path, root: Path) -> Path | None:
    if not isinstance(raw, str) or not raw.strip():
        return None
    candidate = Path(raw).expanduser()
    if candidate.is_absolute():
        return candidate
    for option in (base / candidate, root / candidate):
        if option.exists():
            return option
    return base / candidate


def safe_file(path: Path | None) -> Path | None:
    return path if path is not None and path.is_file() else None


def parse_repeat(path: Path) -> int | None:
    match = re.search(r"(?:^|-)r(\d+)(?:\.[^.]+)?$", path.name)
    return int(match.group(1)) if match else None


def compact_device(value: Any) -> dict[str, Any]:
    if not isinstance(value, Mapping):
        return {}
    keys = ("name", "hardwareModel", "operatingSystem", "processArchitecture",
            "thermalState", "lowPowerModeEnabled")
    return {key: value[key] for key in keys if key in value}


def native_run(path: Path, payload: Mapping[str, Any]) -> dict[str, Any]:
    configuration = payload.get("configuration") if isinstance(payload.get("configuration"), Mapping) else {}
    timing = payload.get("timing") if isinstance(payload.get("timing"), Mapping) else {}
    validation = payload.get("validation") if isinstance(payload.get("validation"), Mapping) else {}
    workload = payload.get("workload") if isinstance(payload.get("workload"), Mapping) else {}
    cpu = number_list(timing.get("cpuWallMilliseconds"))
    gpu = number_list(timing.get("gpuCommandBufferMilliseconds"))
    intervals = number_list(timing.get("frameIntervalMilliseconds"))
    result: dict[str, Any] = {
        "source": source_record(path, path.parents[2]),
        "kind": "offscreen",
        "status": payload.get("status"),
        "iterations": configuration.get("iterations"),
        "repeat": parse_repeat(path),
        "duration_seconds": configuration.get("durationSeconds"),
        "measured_duration_seconds": configuration.get("measuredDurationSeconds"),
        "measured_frame_count": configuration.get("measuredFrameCount"),
        "requested_fps": configuration.get("requestedFPS"),
        "warmup_frames": configuration.get("warmupFrames"),
        "device": compact_device(payload.get("device")),
        "validation": {
            key: validation.get(key) for key in
            ("status", "pipelineCreated", "shaderLibraryCompiled", "commandBuffersCompleted",
             "readbackCompleted", "checksumAndMarkerValid") if key in validation
        },
        "workload": {
            key: workload.get(key) for key in
            ("renderTargetWidth", "renderTargetHeight", "pixelFormat", "sampleCount",
             "depthAttachment", "attachmentContract", "shaderSourceSHA256") if key in workload
        },
        "timing": {
            "cpu_draw_to_completion_wall_ms": stats(cpu, "ms"),
            "metal_gpu_timer_ms": stats(gpu, "ms"),
            "frame_interval_ms": stats(intervals, "ms"),
            "gpu_timer_available_count": timing.get("gpuDurationAvailableCount"),
            "boundaries": {
                "cpu_wall": timing.get("cpuWallBoundary"),
                "gpu_timer": timing.get("gpuTimerBoundary"),
            },
        },
        "readback": {
            key: payload.get("readback", {}).get(key)
            for key in ("checksumValid", "markerValid", "alphaChannelValid", "topRightBlack64Valid")
            if isinstance(payload.get("readback"), Mapping) and key in payload["readback"]
        },
    }
    return result


def native_visible_run(path: Path, payload: Mapping[str, Any], root: Path) -> dict[str, Any]:
    configuration = payload.get("configuration") if isinstance(payload.get("configuration"), Mapping) else {}
    timing = payload.get("timing") if isinstance(payload.get("timing"), Mapping) else {}
    presentation = payload.get("presentation") if isinstance(payload.get("presentation"), Mapping) else {}
    events = presentation.get("presentedDrawableEvents")
    positive_times: list[float] = []
    if isinstance(events, list):
        seen: set[float] = set()
        for event in events:
            if not isinstance(event, Mapping) or not finite_number(event.get("presentedTimeSeconds")):
                continue
            value = float(event["presentedTimeSeconds"])
            if value > 0 and value not in seen:
                seen.add(value)
                positive_times.append(value)
    positive_times.sort()
    intervals = [(b - a) * 1000.0 for a, b in zip(positive_times, positive_times[1:]) if b >= a]
    actual_fps = None
    if len(positive_times) >= 2 and positive_times[-1] > positive_times[0]:
        actual_fps = (len(positive_times) - 1) / (positive_times[-1] - positive_times[0])
    cpu = number_list(timing.get("cpuWallMilliseconds"))
    gpu = number_list(timing.get("gpuCommandBufferMilliseconds"))
    return {
        "source": source_record(path, root),
        "kind": "visible",
        "status": payload.get("status"),
        "iterations": configuration.get("iterations"),
        "repeat": parse_repeat(path),
        "duration_seconds": configuration.get("durationSeconds"),
        "measured_duration_seconds": configuration.get("measuredDurationSeconds"),
        "measured_frame_count": configuration.get("measuredFrameCount"),
        "requested_fps": configuration.get("requestedFPS"),
        "device": compact_device(payload.get("device")),
        "presentation": {
            "support": presentation.get("presentationSupport"),
            "screen_maximum_fps": presentation.get("screenMaximumFramesPerSecond"),
            "preferred_fps": presentation.get("preferredFramesPerSecond"),
            "backing_scale_factor": presentation.get("backingScaleFactor"),
            "drawable_size": [presentation.get("drawableWidthPixels"), presentation.get("drawableHeightPixels")],
            "raw_positive_presented_time_count": len(positive_times),
            "raw_positive_unique_presented_time_count": len(positive_times),
            "recomputed_actual_presented_fps": actual_fps,
            "reported_actual_presented_fps": presentation.get("actualPresentedFPS"),
            "presented_interval_ms": stats(intervals, "ms"),
        },
        "timing": {
            "cpu_submission_wall_ms": stats(cpu, "ms"),
            "metal_gpu_timer_ms": stats(gpu, "ms"),
            "boundaries": {"cpu_wall": timing.get("cpuWallBoundary"), "gpu_timer": timing.get("gpuTimerBoundary")},
        },
    }


def native_aggregate(runs: Sequence[Mapping[str, Any]], metric_key: str) -> dict[str, Any]:
    values: list[float] = []
    run_stats: list[Mapping[str, Any]] = []
    for run in runs:
        metric = run.get("timing", {}).get(metric_key, {}) if isinstance(run.get("timing"), Mapping) else {}
        # Aggregate values are reconstructed from source payloads by the caller;
        # this function is only used for already materialized per-run vectors.
        if isinstance(metric, Mapping):
            run_stats.append(metric)
    return {"run_count": len(runs), "runs": list(run_stats), "combined": stats(values, "ms")}


def aggregate_stat_vectors(vectors: Sequence[Sequence[float]], unit: str = "ms") -> dict[str, Any]:
    combined: list[float] = []
    for vector in vectors:
        combined.extend(float(value) for value in vector if finite_number(value))
    return stats(combined, unit)


def raw_native_vectors(payload: Mapping[str, Any]) -> dict[str, list[float]]:
    timing = payload.get("timing") if isinstance(payload.get("timing"), Mapping) else {}
    return {
        "cpu_wall_ms": number_list(timing.get("cpuWallMilliseconds")),
        "gpu_timer_ms": number_list(timing.get("gpuCommandBufferMilliseconds")),
        "frame_interval_ms": number_list(timing.get("frameIntervalMilliseconds")),
    }


def frame_samples(raw: Mapping[str, Any]) -> list[Mapping[str, Any]]:
    metrics = raw.get("frame_metrics")
    if not isinstance(metrics, Mapping):
        return []
    values = metrics.get("measured")
    return [value for value in values if isinstance(value, Mapping)] if isinstance(values, list) else []


def draw_samples(raw: Mapping[str, Any], key: str) -> list[Mapping[str, Any]]:
    values = raw.get(key)
    if not isinstance(values, Mapping):
        return []
    values = values.get("measured")
    return [value for value in values if isinstance(value, Mapping)] if isinstance(values, list) else []


def android_run(raw_result_path: Path | None, run_record: Mapping[str, Any], root: Path) -> dict[str, Any]:
    result = run_record.get("result") if isinstance(run_record.get("result"), Mapping) else {}
    raw: Mapping[str, Any] = {}
    if raw_result_path is not None and raw_result_path.is_file():
        loaded = read_json(raw_result_path)
        if isinstance(loaded, Mapping):
            raw = loaded
    mode = str(run_record.get("mode", result.get("mode", raw.get("mode", "unknown"))))
    iterations = run_record.get("iterations", result.get("iterations", raw.get("iterations")))
    finish = run_record.get("finish_each_frame", result.get("finish_each_frame", raw.get("finish_each_frame")))
    metrics = frame_samples(raw)
    intervals_obj = raw.get("frame_intervals") if isinstance(raw.get("frame_intervals"), Mapping) else {}
    intervals_raw = intervals_obj.get("measured") if isinstance(intervals_obj.get("measured"), list) else []
    interval_values = [float(item.get("interval_ns")) / 1_000_000.0 for item in intervals_raw
                      if isinstance(item, Mapping) and finite_number(item.get("interval_ns")) and float(item["interval_ns"]) >= 0]
    total = [float(item.get("total_duration_ns")) / 1_000_000.0 for item in metrics if finite_number(item.get("total_duration_ns"))]
    draw = [float(item.get("draw_duration_ns")) / 1_000_000.0 for item in metrics if finite_number(item.get("draw_duration_ns"))]
    swap = [float(item.get("swap_buffers_duration_ns")) / 1_000_000.0 for item in metrics if finite_number(item.get("swap_buffers_duration_ns"))]
    gpu = [float(item.get("gpu_duration_ns")) / 1_000_000.0 for item in metrics if finite_number(item.get("gpu_duration_ns"))]
    deadlines = [float(item.get("deadline_ns")) / 1_000_000.0 for item in metrics if finite_number(item.get("deadline_ns")) and float(item["deadline_ns"]) > 0]
    overrun = [max(0.0, value - deadline) for value, deadline in zip(total, deadlines)] if len(total) == len(deadlines) else []
    deadline_misses = sum(1 for value in overrun if value > 0)
    draw_kind = "draw_completion" if finish is not False else "draw_submission"
    draws = draw_samples(raw, draw_kind)
    draw_field = "draw_completion_wall_ns" if draw_kind == "draw_completion" else "draw_submission_wall_ns"
    draw_values = [float(item.get(draw_field)) / 1_000_000.0 for item in draws
                   if finite_number(item.get(draw_field)) and float(item[draw_field]) >= 0]
    result_egl = result.get("egl_config") if isinstance(result.get("egl_config"), Mapping) else {}
    result_gl = result.get("gl") if isinstance(result.get("gl"), Mapping) else {}
    surface = result.get("surface") if isinstance(result.get("surface"), Mapping) else {}
    run: dict[str, Any] = {
        "source": source_record(raw_result_path, root) if raw_result_path else {"exists": False},
        "run_id": run_record.get("run_id", result.get("run_id", raw.get("run_id"))),
        "mode": mode,
        "worker_mode": run_record.get("worker_mode", mode),
        "iterations": iterations,
        "finish_each_frame": finish,
        "requested_duration_ms": run_record.get("requested_duration_ms", result.get("requested_duration_ms")),
        "requested_warmup_ms": run_record.get("requested_warmup_ms", result.get("requested_warmup_ms")),
        "measured_elapsed_ms": result.get("actual_elapsed_ms"),
        "raw_samples_available": bool(raw),
        "surface": {key: surface.get(key) for key in ("width", "height", "view_width", "view_height") if key in surface},
        "egl_config": {key: result_egl.get(key) for key in ("red_size", "green_size", "blue_size", "alpha_size", "depth_size", "stencil_size", "samples", "sample_buffers") if key in result_egl},
        "gl": {key: result_gl.get(key) for key in ("renderer", "vendor", "version", "timer_query_extension_advertised", "timer_query_samples_collected") if key in result_gl},
        "validation": {
            "status": result.get("status"),
            "gl_error_count": result.get("gl_error_count"),
            "draw_sample_count": len(draw_values),
            "frame_metrics_count": len(metrics),
            "deadline_miss_count": deadline_misses,
            "deadline_miss_rate": (deadline_misses / len(overrun)) if overrun else None,
            "deadline_interpretation": "raw FrameMetrics.DEADLINE duration; overrun=max(TOTAL_DURATION-DEADLINE,0)",
        },
        "telemetry": {
            "frame_metrics_total_duration_ms": stats(total, "ms"),
            "frame_metrics_draw_duration_ms": stats(draw, "ms"),
            "frame_metrics_swap_buffers_duration_ms": stats(swap, "ms"),
            "frame_metrics_gpu_duration_ms": stats(gpu, "ms"),
            "frame_metrics_deadline_overrun_ms": stats(overrun, "ms"),
            "draw_interval_ms": stats(draw_values, "ms"),
            "choreographer_callback_interval_ms": stats(interval_values, "ms"),
            "boundaries": {
                "frame_metrics": raw.get("frame_metrics", {}).get("scope") if isinstance(raw.get("frame_metrics"), Mapping) else None,
                "choreographer": intervals_obj.get("scope"),
                "draw": raw.get(draw_kind, {}).get("scope") if isinstance(raw.get(draw_kind), Mapping) else None,
            },
        },
    }
    return run


def discover_android_reports(root: Path) -> list[Path]:
    paths: list[Path] = []
    for name in ("android-matrix.json", "android-async.json", "performance-workloads.json"):
        candidate = root / name
        if candidate.is_file():
            paths.append(candidate)
    return paths


def load_android(root: Path, explicit: Sequence[Path] = ()) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    reports: list[dict[str, Any]] = []
    runs: list[dict[str, Any]] = []
    seen_raw: set[str] = set()
    paths = list(explicit) if explicit else discover_android_reports(root)
    for path in paths:
        if not path.is_file():
            continue
        payload = read_json(path)
        if not isinstance(payload, Mapping):
            continue
        reports.append({"source": source_record(path, root), "status": payload.get("status"),
                        "schema": payload.get("schema"), "outcome": payload.get("outcome"),
                        "requested": payload.get("requested"), "errors": payload.get("errors", [])})
        raw_runs = payload.get("runs")
        if not isinstance(raw_runs, list):
            continue
        for record in raw_runs:
            if not isinstance(record, Mapping):
                continue
            raw_path = resolve_path(record.get("raw_samples_json_path"), path.parent, root)
            key = str(raw_path.resolve()) if raw_path is not None and raw_path.exists() else str(record.get("run_id"))
            if key in seen_raw:
                continue
            seen_raw.add(key)
            runs.append(android_run(raw_path, record, root))
    return reports, runs


EXECUTION_CONTEXT_OBSERVED = "player_process_observed_across_interval"
EXECUTION_CONTEXT_HEADLESS = "headless_after_player_termination"
EXECUTION_CONTEXT_STRADDLED = "player_terminated_during_run"
EXECUTION_CONTEXT_PRE_OBSERVER = "before_continuous_host_observer_started"


def execution_context_label(value: Any) -> str:
    """Return a short, stable label for the raw benchmark context value."""
    return {
        EXECUTION_CONTEXT_OBSERVED: "observed_player_lifetime",
        EXECUTION_CONTEXT_HEADLESS: "guest_only_after_player_termination",
        EXECUTION_CONTEXT_STRADDLED: "straddled_player_termination",
        EXECUTION_CONTEXT_PRE_OBSERVER: "before_continuous_observer",
        "unclassified": "unclassified",
    }.get(str(value), "unknown")


def is_onscreen_baseline_context(value: Any) -> bool:
    """Whether a group is eligible for the scoped onscreen baseline.

    ``unclassified`` is accepted only for older evidence that predates the
    execution-context manifest.  Once a manifest exists, every run loaded
    from the manifest receives one of the explicit contexts above (or an
    explicit ``unknown`` value and is excluded).
    """
    return value in (None, "unclassified", EXECUTION_CONTEXT_OBSERVED)


def is_guest_only_context(value: Any) -> bool:
    return value in (EXECUTION_CONTEXT_HEADLESS, EXECUTION_CONTEXT_PRE_OBSERVER)


def is_straddled_context(value: Any) -> bool:
    return value == EXECUTION_CONTEXT_STRADDLED


def aggregate_android(runs: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
    # Execution context is part of the aggregation grain.  A guest-only run
    # after the host player died cannot share an "onscreen Android" percentile
    # with a run observed while the player was alive.  Keep the raw context in
    # the group so callers can choose a scoped baseline without losing the
    # guest workload measurements.
    groups: dict[tuple[Any, Any, Any, Any], list[Mapping[str, Any]]] = {}
    for run in runs:
        key = (run.get("mode"), run.get("iterations"), run.get("finish_each_frame"),
               run.get("execution_context", "unclassified"))
        groups.setdefault(key, []).append(run)
    aggregate: list[dict[str, Any]] = []
    for (mode, iterations, finish, execution_context), members in sorted(groups.items(), key=lambda item: str(item[0])):
        def collect(path: Sequence[str]) -> list[float]:
            out: list[float] = []
            for member in members:
                current: Any = member
                for key in path:
                    current = current.get(key, {}) if isinstance(current, Mapping) else {}
                if isinstance(current, Mapping):
                    # Stats intentionally do not contain raw values; aggregate
                    # vectors are reconstructed below from run-level raw files
                    # when available. This fallback is kept empty by design.
                    continue
            return out
        telemetry_keys = ("frame_metrics_total_duration_ms", "frame_metrics_draw_duration_ms",
                          "frame_metrics_swap_buffers_duration_ms", "frame_metrics_gpu_duration_ms",
                          "frame_metrics_deadline_overrun_ms", "frame_metrics_positive_deadline_overrun_ms", "draw_interval_ms",
                          "choreographer_callback_interval_ms")
        combined: dict[str, Any] = {}
        # Recompute aggregate summaries from compact per-run samples retained
        # internally on each run. They are removed before serialization.
        for key in telemetry_keys:
            vectors = [member.get("_vectors", {}).get(key, []) for member in members]
            combined[key] = aggregate_stat_vectors(vectors)
        selected_key = "draw_interval_ms" if mode == "gpu" or mode == "gpu-async" else "frame_metrics_total_duration_ms"
        per_run_p95 = [
            stats(member.get("_vectors", {}).get(selected_key, []), "ms").get("p95")
            for member in members
        ]
        per_run_p95 = [value for value in per_run_p95 if finite_number(value)]
        p95_range = {
            "min": min(per_run_p95), "max": max(per_run_p95)
        } if per_run_p95 else None
        deadline_overrun = combined["frame_metrics_deadline_overrun_ms"]
        positive_deadline_overrun = combined["frame_metrics_positive_deadline_overrun_ms"]
        aggregate.append({
            "mode": mode, "iterations": iterations, "finish_each_frame": finish,
            "execution_context": execution_context,
            "execution_context_label": execution_context_label(execution_context),
            "run_count": len(members), "run_ids": [member.get("run_id") for member in members],
            "combined": combined,
            "selected_metric": selected_key,
            "per_run_selected_metric_p95_ms": per_run_p95,
            "per_run_selected_metric_p95_range_ms": p95_range,
            "deadline_miss_count": sum(int(member.get("validation", {}).get("deadline_miss_count") or 0) for member in members),
            "deadline_sample_count": sum(len(member.get("_vectors", {}).get("frame_metrics_deadline_overrun_ms", [])) for member in members),
            "deadline_overrun_p95_ms": deadline_overrun.get("p95"),
            "positive_deadline_overrun_p95_ms": positive_deadline_overrun.get("p95"),
            "positive_deadline_overrun_max_ms": positive_deadline_overrun.get("max"),
        })
    return aggregate


def attach_android_vectors(runs: list[dict[str, Any]], root: Path) -> None:
    """Load the same raw JSON a second time for aggregate-only vectors.

    The vectors live only in memory.  They are deliberately not serialized so
    ``analysis.json`` stays useful as a summary rather than another raw dump.
    """
    for run in runs:
        path = Path(run.get("source", {}).get("path", ""))
        raw = read_json(path) if path.is_file() else {}
        metrics = frame_samples(raw) if isinstance(raw, Mapping) else []
        intervals_obj = raw.get("frame_intervals", {}) if isinstance(raw, Mapping) and isinstance(raw.get("frame_intervals"), Mapping) else {}
        intervals_raw = intervals_obj.get("measured", []) if isinstance(intervals_obj.get("measured"), list) else []
        intervals = [float(item.get("interval_ns")) / 1e6 for item in intervals_raw if isinstance(item, Mapping) and finite_number(item.get("interval_ns")) and float(item["interval_ns"]) >= 0]
        total = [float(item["total_duration_ns"]) / 1e6 for item in metrics if finite_number(item.get("total_duration_ns"))]
        draw = [float(item["draw_duration_ns"]) / 1e6 for item in metrics if finite_number(item.get("draw_duration_ns"))]
        swap = [float(item["swap_buffers_duration_ns"]) / 1e6 for item in metrics if finite_number(item.get("swap_buffers_duration_ns"))]
        gpu = [float(item["gpu_duration_ns"]) / 1e6 for item in metrics if finite_number(item.get("gpu_duration_ns"))]
        deadlines = [float(item["deadline_ns"]) / 1e6 for item in metrics if finite_number(item.get("deadline_ns")) and float(item["deadline_ns"]) > 0]
        overrun = [max(0.0, value - deadline) for value, deadline in zip(total, deadlines)] if len(total) == len(deadlines) else []
        draw_kind = "draw_completion" if run.get("finish_each_frame") is not False else "draw_submission"
        draw_field = "draw_completion_wall_ns" if draw_kind == "draw_completion" else "draw_submission_wall_ns"
        ds = draw_samples(raw, draw_kind) if isinstance(raw, Mapping) else []
        draw_values = [float(item[draw_field]) / 1e6 for item in ds if finite_number(item.get(draw_field)) and float(item[draw_field]) >= 0]
        run["_vectors"] = {
            "frame_metrics_total_duration_ms": total,
            "frame_metrics_draw_duration_ms": draw,
            "frame_metrics_swap_buffers_duration_ms": swap,
            "frame_metrics_gpu_duration_ms": gpu,
            "frame_metrics_deadline_overrun_ms": overrun,
            "frame_metrics_positive_deadline_overrun_ms": [value for value in overrun if value > 0],
            "draw_interval_ms": draw_values,
            "choreographer_callback_interval_ms": intervals,
        }


def strip_private_vectors(value: Any) -> Any:
    if isinstance(value, Mapping):
        return {key: strip_private_vectors(item) for key, item in value.items() if key != "_vectors"}
    if isinstance(value, list):
        return [strip_private_vectors(item) for item in value]
    return value


def load_input_response(root: Path) -> dict[str, Any] | None:
    path = root / "input-response.json"
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return None
    samples = payload.get("samples") if isinstance(payload.get("samples"), list) else []
    observations_value = payload.get("frame_observations", payload.get("marker_observations"))
    observations = observations_value if isinstance(observations_value, list) else []
    roundtrips = []
    for item in samples:
        if not isinstance(item, Mapping):
            continue
        value = item.get("command_to_captured_feedback_ms", item.get("roundtrip_ms"))
        if finite_number(value):
            roundtrips.append(float(value))
    copies = [float(item["copy_ms"]) for item in observations if isinstance(item, Mapping) and finite_number(item.get("copy_ms"))]
    acks = []
    for item in observations:
        if not isinstance(item, Mapping):
            continue
        value = item.get("header_copy_decode_to_ack_flush_ms", item.get("header_to_ack_ms"))
        if finite_number(value):
            acks.append(float(value))
    arrivals = []
    for item in observations:
        if not isinstance(item, Mapping):
            continue
        value = item.get("marker_observed_ns", item.get("arrival_ns"))
        if finite_number(value):
            arrivals.append(float(value))
    arrival_intervals = [(b - a) / 1e6 for a, b in zip(arrivals, arrivals[1:]) if b >= a]
    unique_frames = len({item.get("frame_id") for item in observations if isinstance(item, Mapping) and item.get("frame_id") is not None})
    return {
        "source": source_record(path, root),
        "status": payload.get("status"),
        "requested_samples": payload.get("requested_samples"),
        "received_samples": len(roundtrips),
        "software_input_to_capture_ms": stats(roundtrips, "ms"),
        "mmap_copy_ms": stats(copies, "ms"),
        "header_to_ack_ms": stats(acks, "ms"),
        "frame_arrival_interval_ms": stats(arrival_intervals, "ms"),
        "observed_frames": len(observations),
        "unique_workload_frames": unique_frames,
        "duplicate_captures": len(observations) - unique_frames,
        "scope": {
            "physical_input_to_photon_measured": False,
            "mac_scanout_measured": False,
            "additional_screenshot_consumer": True,
            "boundary": "end of flushed DOWN/UP stdin pair to first copied and decoded feedback marker",
        },
    }


def load_input_workload_binding(root: Path) -> dict[str, Any] | None:
    """Load the exact guest/host binding for the separate input session.

    The binding manifest is intentionally summarized here.  The detailed
    private result and sample paths remain evidence references; the analysis
    output only needs the counts and the two verification predicates that
    establish that the 30 host commands exercised the intended guest workload.
    """
    path = root / "input-workload-binding.json"
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return None
    return {
        "source": source_record(path, root),
        "schema": payload.get("schema"),
        "run_id": payload.get("run_id"),
        "session_epoch": payload.get("session_epoch"),
        "guest_touch_down_events": payload.get("guest_touch_down_events"),
        "host_feedback_samples": payload.get("host_feedback_samples"),
        "all_toggles_match_in_order": payload.get("all_toggles_match_in_order"),
        "all_touches_match_command_coordinates_within_one_pixel": payload.get(
            "all_touches_match_command_coordinates_within_one_pixel"
        ),
        "posthoc_run_id_verification": payload.get("posthoc_run_id_verification"),
        "live_intent_extra_verification": payload.get("live_intent_extra_verification"),
        "scope": "Separate input workload binding session; not part of the pre-metal player-lifetime validity split.",
    }


def load_capture_only(root: Path) -> dict[str, Any] | None:
    path = root / "capture-only.json"
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return None
    observations_value = payload.get("frame_observations", payload.get("marker_observations"))
    observations = observations_value if isinstance(observations_value, list) else []
    copies = [float(item["copy_ms"]) for item in observations if isinstance(item, Mapping) and finite_number(item.get("copy_ms"))]
    flushes = []
    for item in observations:
        if not isinstance(item, Mapping):
            continue
        value = item.get("header_copy_decode_to_ack_flush_ms", item.get("header_to_ack_ms"))
        if finite_number(value):
            flushes.append(float(value))
    throughput = payload.get("capture_throughput") if isinstance(payload.get("capture_throughput"), Mapping) else {}
    return {
        "source": source_record(path, root),
        "status": payload.get("status"),
        "capture_only": payload.get("capture_only") is True,
        "raw_capture_frame_count": payload.get("raw_capture_frame_count", len(observations)),
        "unique_marker_count": throughput.get("unique_marker_count", payload.get("unique_workload_frames")),
        "raw_capture_fps": throughput.get("raw_capture_fps", payload.get("raw_capture_fps")),
        "unique_marker_observation_fps": throughput.get("unique_marker_observation_fps", payload.get("unique_marker_observation_fps")),
        "raw_capture_elapsed_seconds": throughput.get("raw_capture_elapsed_seconds"),
        "marker_elapsed_seconds": throughput.get("marker_elapsed_seconds"),
        "mmap_copy_ms": stats(copies, "ms"),
        "header_copy_decode_to_ack_flush_ms": stats(flushes, "ms"),
        "observed_frames": len(observations),
        "duplicate_captures": payload.get("duplicate_captures", len(observations) - len({
            item.get("frame_id") for item in observations if isinstance(item, Mapping) and item.get("frame_id") is not None
        })),
        "scope": {
            "additional_screenshot_consumer": True,
            "input_commands_sent": False,
            "adb_input_stall": False,
            "physical_input_to_photon_measured": False,
            "mac_scanout_measured": False,
            "boundary": "MMAP frame arrival through copy/decode/ACK flush; capture-only observer",
        },
    }


def load_frametimeline_analysis(root: Path) -> dict[str, Any] | None:
    path = root / "frametimeline-analysis.json"
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return None
    ring_bytes = payload.get("ring_buffer_bytes_overwritten")
    return {
        "source": source_record(path, root),
        "schema": payload.get("schema"),
        "session_epoch": payload.get("session_epoch"),
        "source_trace_sha256": payload.get("source_trace_sha256"),
        "app_layer_rows": payload.get("app_layer_rows"),
        "unique_actual_slice_ids": payload.get("unique_actual_slice_ids"),
        "retained_app_span_seconds": payload.get("retained_app_span_seconds"),
        "row_groups": payload.get("row_groups"),
        "expected_matching_rows": payload.get("expected_matching_rows"),
        "end_overrun_ms": payload.get("end_overrun_ms"),
        "ring_buffer_bytes_overwritten": ring_bytes,
        "ring_buffer_mebibytes_overwritten": (float(ring_bytes) / (1024 * 1024)) if finite_number(ring_bytes) else None,
        "ring_buffer_chunks_overwritten": payload.get("ring_buffer_chunks_overwritten"),
        "scope": "Separate instrumented session2 scroll diagnostic; retained trace tail only; no SurfaceView presented-FPS assertion.",
        "limits": payload.get("limits", []),
    }


def _first_int(text: str, label: str) -> int | None:
    match = re.search(rf"^\s*{re.escape(label)}:\s+(\d+)", text, flags=re.MULTILINE)
    return int(match.group(1)) if match else None


def _memory_snapshot(text: str) -> dict[str, Any]:
    page_match = re.search(r"page size of (\d+) bytes", text)
    page_size = int(page_match.group(1)) if page_match else None
    values = {
        label: _first_int(text, label)
        for label in ("Swapins", "Swapouts", "Pages free", "Pages active", "Pages inactive",
                      "Pages stored in compressor", "Pages occupied by compressor")
    }
    return {"page_size_bytes": page_size, "counters": values}


def _resource_lines(text: str) -> list[str]:
    selected: list[str] = []
    for line in text.splitlines():
        stripped = line.strip()
        if (stripped.startswith("Load Avg:") or stripped.startswith("CPU usage:")
                or stripped.startswith("PhysMem:") or stripped.startswith("VM:")
                or stripped.startswith("Processes:") or stripped.startswith("PID    COMMAND")):
            selected.append(stripped)
    return selected


def load_host_context(root: Path) -> dict[str, Any] | None:
    """Summarize host contention observations without treating them as lab data."""
    memory_path = root / "host-memory-observation.json"
    resource_path = root / "host-resource-context.txt"
    if not memory_path.is_file() and not resource_path.is_file():
        return None
    result: dict[str, Any] = {
        "scope": "Host observation during the user's normal desktop session; not an isolated lab baseline.",
        "current_apps_kept_running": True,
    }
    if memory_path.is_file():
        payload = read_json(memory_path)
        if isinstance(payload, Mapping):
            before_text = str(payload.get("vm_stat", ""))
            after = payload.get("after_10s") if isinstance(payload.get("after_10s"), Mapping) else {}
            after_text = str(after.get("vm_stat", ""))
            before = _memory_snapshot(before_text)
            after_snapshot = _memory_snapshot(after_text)
            page_size = before.get("page_size_bytes") or after_snapshot.get("page_size_bytes")
            counters_before = before.get("counters", {})
            counters_after = after_snapshot.get("counters", {})
            delta: dict[str, Any] = {}
            for label in ("Swapins", "Swapouts"):
                start, end = counters_before.get(label), counters_after.get(label)
                if isinstance(start, int) and isinstance(end, int):
                    pages = end - start
                    delta[label] = {
                        "pages": pages,
                        "bytes": pages * page_size if isinstance(page_size, int) else None,
                        "mebibytes": (pages * page_size / (1024 * 1024)) if isinstance(page_size, int) else None,
                    }
            result["memory"] = {
                "source": source_record(memory_path, root),
                "observed_at_utc": payload.get("utc"),
                "after_10s_at_utc": after.get("utc") if isinstance(after, Mapping) else None,
                "page_size_bytes": page_size,
                "swap_delta_after_10s": delta,
                "swap_usage_before": str(payload.get("swap_usage", "")).strip(),
                "swap_usage_after": str(after.get("swap_usage", "")).strip() if isinstance(after, Mapping) else None,
                "thermal_text": str(payload.get("thermal", "")).strip(),
            }
    if resource_path.is_file():
        text = resource_path.read_text(encoding="utf-8", errors="replace")
        result["resource"] = {
            "source": source_record(resource_path, root),
            "selected_observations": _resource_lines(text),
        }
    return result


def load_host_resources(root: Path) -> dict[str, Any] | None:
    """Summarize the process-resource observer without copying observations."""
    path = root / "host-resources.json"
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return None
    observations = payload.get("observations") if isinstance(payload.get("observations"), list) else []
    role_data: dict[str, dict[str, Any]] = {}
    for item in observations:
        if not isinstance(item, Mapping):
            continue
        role = str(item.get("role", "unknown"))
        entry = role_data.setdefault(role, {"observation_count": 0, "pids": set(), "first_utc": None, "last_utc": None})
        entry["observation_count"] += 1
        pid = item.get("pid")
        if finite_number(pid):
            entry["pids"].add(int(pid))
        timestamp = item.get("utc")
        if isinstance(timestamp, str):
            if entry["first_utc"] is None or timestamp < entry["first_utc"]:
                entry["first_utc"] = timestamp
            if entry["last_utc"] is None or timestamp > entry["last_utc"]:
                entry["last_utc"] = timestamp
    roles = []
    for role in sorted(role_data):
        entry = role_data[role]
        roles.append({
            "role": role,
            "observation_count": entry["observation_count"],
            "pids": sorted(entry["pids"]),
            "first_utc": entry["first_utc"],
            "last_utc": entry["last_utc"],
        })
    return {
        "source": source_record(path, root),
        "schema": payload.get("schema"),
        "status": payload.get("status"),
        "failure": payload.get("failure"),
        "duration_seconds": payload.get("duration_seconds"),
        "session_epoch": payload.get("session_epoch"),
        "process_id": payload.get("process_id"),
        "observation_count": len(observations),
        "roles": roles,
        "limits": payload.get("limits", []),
        "scope": "Process resource observer for the initial QEMU/player tree; no GPU utilization or system-wide attribution.",
    }


def load_player_jetsam_evidence(root: Path, player_pid: Any) -> dict[str, Any] | None:
    """Locate the raw unified-log exit line for the measured player PID."""
    path = root / "player-jetsam-evidence.log"
    if not path.is_file():
        return None
    text = path.read_text(encoding="utf-8", errors="replace")
    pid_text = str(int(player_pid)) if finite_number(player_pid) else str(player_pid)
    matched_line_number: int | None = None
    matched_line: str | None = None
    for line_number, line in enumerate(text.splitlines(), start=1):
        if "OS_REASON_JETSAM" in line and f"[{pid_text}]" in line:
            matched_line_number = line_number
            matched_line = line.strip()
    source = source_record(path, root)
    return {
        "source": source,
        "matched": matched_line_number is not None,
        "line_number": matched_line_number,
        "sha256": source.get("sha256"),
        "pid": int(player_pid) if finite_number(player_pid) else player_pid,
        "reason": "OS_REASON_JETSAM" if matched_line_number is not None else None,
        "matched_line": matched_line,
        "scope": "Raw unified-log excerpt; exact launchd exit evidence for the measured player PID.",
    }


def load_execution_validity(root: Path) -> dict[str, Any] | None:
    """Load the pre-metal player-lifetime manifest and split run contexts.

    The manifest is the authority for whether a run can be described as an
    onscreen-player observation.  It is deliberately separate from the raw
    guest timing files: the guest workload remains useful after the host
    player exits, but those results must be labeled guest-only.
    """
    path = root / "benchmark-validity-before-metal.json"
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return None
    raw_runs = payload.get("runs") if isinstance(payload.get("runs"), list) else []
    compact_runs: list[dict[str, Any]] = []
    context_counts: dict[str, int] = {}
    for record in raw_runs:
        if not isinstance(record, Mapping):
            continue
        context = str(record.get("execution_context", "unknown"))
        context_counts[context] = context_counts.get(context, 0) + 1
        compact_runs.append({
            "source": record.get("source"),
            "run_id": record.get("run_id"),
            "mode": record.get("mode"),
            "iterations": record.get("iterations"),
            "repeat": record.get("repeat"),
            "started_at_utc": record.get("started_at_utc"),
            "finished_at_utc": record.get("finished_at_utc"),
            "execution_context": context,
            "execution_context_label": execution_context_label(context),
            "onscreen_baseline_eligible": context == EXECUTION_CONTEXT_OBSERVED,
            "guest_only": is_guest_only_context(context),
            "straddled_player_termination": is_straddled_context(context),
        })
    host_resources = load_host_resources(root)
    jetsam_evidence = load_player_jetsam_evidence(root, payload.get("player_pid"))
    manifest_evidence = payload.get("termination_evidence") if isinstance(payload.get("termination_evidence"), Mapping) else None
    if jetsam_evidence is None and manifest_evidence is not None:
        jetsam_evidence = dict(manifest_evidence)
    return {
        "source": source_record(path, root),
        "schema": payload.get("schema"),
        "host_executable_sha256": payload.get("host_executable_sha256"),
        "player": {
            "pid": payload.get("player_pid"),
            "first_sample_utc": payload.get("player_first_sample"),
            "last_sample_utc": payload.get("player_last_sample"),
            "termination_observed_at_utc": payload.get("player_termination_observed_at_utc"),
            "termination_reason": payload.get("termination_reason"),
            "termination_evidence": jetsam_evidence,
        },
        "runtime": {
            "pid": payload.get("runtime_pid"),
            "last_sample_utc": payload.get("runtime_last_sample"),
        },
        "run_count": len(compact_runs),
        "context_counts": context_counts,
        "observed_player_lifetime_run_count": context_counts.get(EXECUTION_CONTEXT_OBSERVED, 0),
        "headless_run_count": context_counts.get(EXECUTION_CONTEXT_HEADLESS, 0),
        "straddled_run_count": context_counts.get(EXECUTION_CONTEXT_STRADDLED, 0),
        "pre_observer_run_count": context_counts.get(EXECUTION_CONTEXT_PRE_OBSERVER, 0),
        "runs": compact_runs,
        "limits": payload.get("limits", []),
        "host_resources": host_resources,
        "termination_evidence": jetsam_evidence,
        "scope": "Run-level execution context for the pre-metal Android workload; host sampling is not native presentation proof.",
        "onscreen_baseline_warning": "NOT a whole onscreen Android batch and NOT a stability pass; only runs observed while the player was alive are eligible for the onscreen baseline.",
    }


def annotate_android_execution_context(
    runs: list[dict[str, Any]], validity: Mapping[str, Any] | None
) -> None:
    """Attach the manifest context to each loaded Android run in memory."""
    if validity is None:
        for run in runs:
            run.setdefault("execution_context", "unclassified")
            run.setdefault("execution_context_label", execution_context_label(run.get("execution_context")))
            run.setdefault("onscreen_baseline_eligible", True)
        return
    by_id = {
        str(item.get("run_id")): item
        for item in validity.get("runs", [])
        if isinstance(item, Mapping) and item.get("run_id") is not None
    }
    for run in runs:
        item = by_id.get(str(run.get("run_id")))
        if item is None:
            run["execution_context"] = "unknown"
            run["execution_context_label"] = "unknown"
            run["onscreen_baseline_eligible"] = False
            run["execution_context_source"] = "benchmark-validity-before-metal.json (run id not found)"
            continue
        run["execution_context"] = item.get("execution_context", "unknown")
        run["execution_context_label"] = item.get("execution_context_label", execution_context_label(run.get("execution_context")))
        run["onscreen_baseline_eligible"] = bool(item.get("onscreen_baseline_eligible"))
        run["guest_only"] = bool(item.get("guest_only"))
        run["straddled_player_termination"] = bool(item.get("straddled_player_termination"))
        run["execution_context_source"] = "benchmark-validity-before-metal.json"


def discover_perfetto(root: Path, android_reports: Sequence[Mapping[str, Any]]) -> dict[str, Any]:
    paths: list[Path] = []
    for report in android_reports:
        source = report.get("source", {}) if isinstance(report, Mapping) else {}
        path = Path(source.get("path", "")) if isinstance(source, Mapping) else Path()
        if path.is_file():
            payload = read_json(path)
            trace = payload.get("trace") if isinstance(payload, Mapping) else None
            if isinstance(trace, Mapping):
                local = resolve_path(trace.get("local_trace_path"), path.parent, root)
                if local is not None and local.is_file():
                    paths.append(local)
    paths.extend(root.glob("perfetto-*.pftrace"))
    unique: list[Path] = []
    seen: set[str] = set()
    for path in paths:
        key = str(path.resolve())
        if key not in seen:
            seen.add(key)
            unique.append(path)
    return {
        "files": [source_record(path, root) for path in unique],
        "analysis_scope": "Perfetto trace artifacts are recorded separately; this report does not infer SurfaceView presentation FPS from them.",
    }


def load_preflight_contract(root: Path) -> dict[str, Any] | None:
    """Record the latest exact GPU preflight without treating it as a matrix run.

    The preflight is useful for explaining the attachment mismatch in the
    native comparison, but it is intentionally kept outside the Android
    baseline aggregates.  Prefer the v4 probe because it records stencil_size;
    older preflight files remain fallback evidence only when v4 is absent.
    """
    candidates = sorted(root.glob("results-preflight-v4-*.json"))
    if not candidates:
        candidates = sorted(root.glob("results-preflight-*.json"))
    if not candidates:
        return None
    path = candidates[-1]
    payload = read_json(path)
    if not isinstance(payload, Mapping) or payload.get("mode") != "gpu":
        return None
    egl = payload.get("egl_config") if isinstance(payload.get("egl_config"), Mapping) else {}
    gl = payload.get("gl") if isinstance(payload.get("gl"), Mapping) else {}
    return {
        "source": source_record(path, root),
        "status": payload.get("status"),
        "surface": payload.get("surface"),
        "egl_config": {key: egl.get(key) for key in (
            "red_size", "green_size", "blue_size", "alpha_size", "depth_size",
            "stencil_size", "samples", "sample_buffers") if key in egl},
        "renderer": gl.get("renderer"),
        "gl_error_count": payload.get("gl_error_count"),
        "counts": payload.get("counts"),
        "scope": "GPU preflight contract evidence; excluded from formal Android baseline aggregates.",
    }


def build_comparisons(
    native_runs: Sequence[Mapping[str, Any]],
    android_runs: Sequence[Mapping[str, Any]],
    android_aggregates: Sequence[Mapping[str, Any]],
    native_aggregates: Sequence[Mapping[str, Any]] = (),
) -> list[dict[str, Any]]:
    native_by_iter: dict[Any, list[Mapping[str, Any]]] = {}
    for run in native_runs:
        if run.get("kind") == "offscreen":
            native_by_iter.setdefault(run.get("iterations"), []).append(run)
    # ``native_aggregates`` is built from all raw native timing arrays.  Use
    # its pooled statistics for the cross-runtime ratio; averaging per-run
    # percentiles would answer a different question and can hide tail weight.
    native_aggregate_by_iter = {
        aggregate.get("iterations"): aggregate
        for aggregate in native_aggregates
        if isinstance(aggregate, Mapping)
    }
    comparisons: list[dict[str, Any]] = []
    for aggregate in android_aggregates:
        if aggregate.get("mode") != "gpu" or aggregate.get("finish_each_frame") is not True:
            continue
        iterations = aggregate.get("iterations")
        native = native_by_iter.get(iterations, [])
        if not native:
            continue
        native_aggregate = native_aggregate_by_iter.get(iterations)
        native_combined = native_aggregate.get("combined", {}) if isinstance(native_aggregate, Mapping) else {}
        native_pooled_cpu = native_combined.get("cpu_wall_ms", {}) if isinstance(native_combined, Mapping) else {}
        if not isinstance(native_pooled_cpu, Mapping) or not finite_number(native_pooled_cpu.get("p50")):
            # Without the raw-derived native aggregate there is no valid
            # pooled comparison denominator.  Keep the run diagnostics in
            # their source sections rather than silently reverting to a mean
            # of per-run percentiles.
            continue
        native_cpu = [run.get("timing", {}).get("cpu_draw_to_completion_wall_ms", {}) for run in native]
        native_gpu = [run.get("timing", {}).get("metal_gpu_timer_ms", {}) for run in native]
        android_stats = aggregate.get("combined", {}).get("draw_interval_ms", {})
        native_p50 = [entry.get("p50") for entry in native_cpu if finite_number(entry.get("p50"))]
        native_p95 = [entry.get("p95") for entry in native_cpu if finite_number(entry.get("p95"))]
        native_p99 = [entry.get("p99") for entry in native_cpu if finite_number(entry.get("p99"))]
        native_p95_range = {
            "min": min(native_p95), "max": max(native_p95)
        } if native_p95 else None
        comparison = {
            "iterations": iterations,
            "android_metric": "draw_completion_wall_ms (glDrawArrays through glFinish)",
            "native_metric": "cpu_draw_to_completion_wall_ms (drawPrimitives through commit and waitUntilCompleted)",
            "android": android_stats,
            "native_pooled_cpu_wall_ms": native_pooled_cpu,
            "native_per_run_p50": native_p50,
            "native_per_run_p95": native_p95,
            "native_per_run_p99": native_p99,
            "native_per_run_p95_range_ms": native_p95_range,
            "ratio_android_p50_to_native_p50": ratio(android_stats.get("p50"), native_pooled_cpu.get("p50")),
            "ratio_android_p95_to_native_p95": ratio(android_stats.get("p95"), native_pooled_cpu.get("p95")),
            "ratio_android_p99_to_native_p99": ratio(android_stats.get("p99"), native_pooled_cpu.get("p99")),
            "interpretation": "Boundary-aligned diagnostic only; the measured Android preflight is RGBA8/depth24/stencil8/samples0 while the native reference is rgba8Unorm/depth32Float/no-stencil/sampleCount1. Both disable depth testing, but attachment and translation costs remain different.",
            "native_gpu_timer_kept_separate": [entry for entry in native_gpu],
        }
        comparisons.append(comparison)
    return comparisons


def make_svg(comparisons: Sequence[Mapping[str, Any]], path: Path) -> bool:
    rows: list[tuple[str, float | None, float | None]] = []
    for item in comparisons:
        iterations = item.get("iterations")
        android = item.get("android", {})
        rows.append((f"i{iterations}", android.get("p50"), android.get("p95")))
    rows = [row for row in rows if finite_number(row[1]) and finite_number(row[2])]
    if not rows:
        return False
    width, height = 860, 420
    left, right, top, bottom = 86, 28, 42, 64
    plot_w, plot_h = width - left - right, height - top - bottom
    maximum = max(float(row[2]) for row in rows) * 1.15 or 1.0
    def y(value: float) -> float:
        return top + plot_h * (1.0 - value / maximum)
    parts = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" viewBox="0 0 {width} {height}">',
             '<rect width="100%" height="100%" fill="#111827"/>',
             '<text x="28" y="25" fill="#f9fafb" font-family="-apple-system,BlinkMacSystemFont,sans-serif" font-size="16">Android glFinish wall interval (recomputed)</text>']
    for tick in range(5):
        value = maximum * tick / 4.0
        yy = y(value)
        parts.append(f'<line x1="{left}" y1="{yy:.2f}" x2="{width-right}" y2="{yy:.2f}" stroke="#374151"/>')
        parts.append(f'<text x="{left-8}" y="{yy+4:.2f}" text-anchor="end" fill="#9ca3af" font-size="11">{value:.2f}</text>')
    step = plot_w / max(1, len(rows))
    for index, (label, p50, p95) in enumerate(rows):
        x = left + step * (index + 0.5)
        bar_w = min(32, step * 0.24)
        for offset, value, color in ((-bar_w * 0.6, p50, "#60a5fa"), (bar_w * 0.6, p95, "#f59e0b")):
            yy = y(float(value))
            parts.append(f'<rect x="{x+offset-bar_w/2:.2f}" y="{yy:.2f}" width="{bar_w:.2f}" height="{top+plot_h-yy:.2f}" fill="{color}" rx="3"/>')
        parts.append(f'<text x="{x:.2f}" y="{height-38}" text-anchor="middle" fill="#d1d5db" font-size="12">{html.escape(label)}</text>')
    parts += ['<rect x="650" y="22" width="12" height="12" fill="#60a5fa"/><text x="668" y="33" fill="#d1d5db" font-size="11">p50</text>',
              '<rect x="710" y="22" width="12" height="12" fill="#f59e0b"/><text x="728" y="33" fill="#d1d5db" font-size="11">p95</text>',
              '<text x="430" y="405" text-anchor="middle" fill="#9ca3af" font-size="11">ms; comparison excludes native GPU timer and presented-frame proof</text>', '</svg>']
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(parts) + "\n", encoding="utf-8")
    return True


def report_markdown(analysis: Mapping[str, Any]) -> str:
    native = analysis.get("native", {})
    android = analysis.get("android", {})
    native_runs = native.get("offscreen_runs", []) if isinstance(native, Mapping) else []
    native_groups = native.get("offscreen_aggregates", []) if isinstance(native, Mapping) else []
    native_visible = native.get("visible_runs", []) if isinstance(native, Mapping) else []
    native_visible_selfcheck = native.get("visible_selfcheck_runs", []) if isinstance(native, Mapping) else []
    android_runs = android.get("runs", []) if isinstance(android, Mapping) else []
    android_aggregates = (
        android.get("onscreen_baseline_aggregates", android.get("aggregates", []))
        if isinstance(android, Mapping) else []
    )
    android_guest_aggregates = android.get("guest_only_aggregates", []) if isinstance(android, Mapping) else []
    android_pre_observer_aggregates = android.get("pre_observer_aggregates", []) if isinstance(android, Mapping) else []
    android_straddled_aggregates = android.get("straddled_aggregates", []) if isinstance(android, Mapping) else []
    all_android_aggregates = android.get("aggregates", []) if isinstance(android, Mapping) else []
    android_non_onscreen_aggregates = [
        group for group in all_android_aggregates
        if isinstance(group, Mapping) and not is_onscreen_baseline_context(group.get("execution_context"))
    ]
    comparisons = analysis.get("comparisons", []) if isinstance(analysis.get("comparisons"), list) else []
    execution_validity = (
        android.get("execution_validity")
        if isinstance(android, Mapping) and isinstance(android.get("execution_validity"), Mapping)
        else analysis.get("execution_validity")
        if isinstance(analysis.get("execution_validity"), Mapping)
        else None
    )
    host = analysis.get("host_context") if isinstance(analysis.get("host_context"), Mapping) else None
    input_response = analysis.get("input_response") if isinstance(analysis.get("input_response"), Mapping) else None
    input_binding = analysis.get("input_workload_binding") if isinstance(analysis.get("input_workload_binding"), Mapping) else None
    capture_only = analysis.get("capture_only") if isinstance(analysis.get("capture_only"), Mapping) else None
    frametimeline = analysis.get("frametimeline") if isinstance(analysis.get("frametimeline"), Mapping) else None
    lines = ["# MeoMeoPlayer performance validation", "", f"Generated: `{analysis.get('generated_at_utc')}`", ""]
    lines.append(f"Evidence root: `{analysis.get('evidence_root')}`")
    lines.append("")
    lines.append(f"Native offscreen runs: **{len(native_runs)}**. Native visible formal runs: **{len(native_visible)}**. Native visible selfcheck runs: **{len(native_visible_selfcheck)}**. Android workload runs: **{len(android_runs)}**. Onscreen-baseline groups: **{len(android_aggregates)}**.")
    lines.append("")
    if not android_runs:
        lines.append("Android ma trận chưa xuất hiện trong thư mục bằng chứng tại thời điểm phân tích; báo cáo chỉ ghi nhận native reference và các input đã có.")
        lines.append("")
    lines.append("## Số đo và ranh giới")
    lines.append("")
    lines.append("Native offscreen đo khoảng CPU từ `drawPrimitives` tới `commit`/`waitUntilCompleted`, đồng thời giữ riêng thời lượng GPU Metal từ `gpuStartTime` tới `gpuEndTime`. Android GPU đồng bộ đo khoảng `glDrawArrays` tới `glFinish`; đây là thời gian hoàn tất hàng đợi/driver trên wall clock, không phải GPU timer thuần.")
    lines.append("")
    contract = analysis.get("comparison_contract") if isinstance(analysis.get("comparison_contract"), Mapping) else {}
    preflight = contract.get("android_preflight") if isinstance(contract, Mapping) else None
    if isinstance(preflight, Mapping) and isinstance(preflight.get("egl_config"), Mapping):
        egl = preflight["egl_config"]
        lines.append(f"GPU preflight đã ghi nhận Android `{egl.get('red_size')}/{egl.get('green_size')}/{egl.get('blue_size')}/{egl.get('alpha_size')}` RGBA, depth `{egl.get('depth_size')}`, stencil `{egl.get('stencil_size')}`, samples `{egl.get('samples')}`. Native reference dùng `rgba8Unorm`, `depth32Float`, không stencil, sample count 1 (tương đương single-sample/no-MSAA). Đây là khác biệt đã quan sát, không còn để ở trạng thái unknown trong phần diễn giải của báo cáo.")
        lines.append("")
    lines.append("`FrameMetrics` của Android được báo cáo theo `TOTAL_DURATION`, `DRAW_DURATION`, `SWAP_BUFFERS_DURATION`, `GPU_DURATION` và phần vượt `DEADLINE` theo raw duration. Đây là callback metrics của window; `Choreographer` chỉ là cadence callback. Báo cáo không chuyển chúng thành FPS presented của `GLSurfaceView`.")
    lines.append("")
    if execution_validity:
        player = execution_validity.get("player", {}) if isinstance(execution_validity.get("player"), Mapping) else {}
        runtime = execution_validity.get("runtime", {}) if isinstance(execution_validity.get("runtime"), Mapping) else {}
        observed_count = execution_validity.get("observed_player_lifetime_run_count", 0)
        headless_count = execution_validity.get("headless_run_count", 0)
        straddled_count = execution_validity.get("straddled_run_count", 0)
        pre_observer_count = execution_validity.get("pre_observer_run_count", 0)
        lines.append("## Android execution-context validity")
        lines.append("")
        lines.append("**NOT a whole onscreen Android batch. NOT a stability pass.** Đây là baseline có điều kiện theo từng run: chỉ các run được host observer ghi nhận trong lúc player còn sống mới vào bảng onscreen bên dưới.")
        lines.append("")
        lines.append("| context | runs | treatment |")
        lines.append("|---|---:|---|")
        lines.append(f"| player observed across interval | {observed_count} | đủ điều kiện cho scoped onscreen baseline |")
        lines.append(f"| headless after player termination | {headless_count} | giữ riêng như guest-only; không gộp vào onscreen |")
        lines.append(f"| player terminated during run | {straddled_count} | giữ riêng; không gộp vào observed hoặc headless |")
        lines.append(f"| before continuous host observer | {pre_observer_count} | giữ riêng; không có bằng chứng host-lifetime liên tục |")
        lines.append("")
        lines.append(f"Player PID `{player.get('pid', '—')}` được quan sát từ `{player.get('first_sample_utc', '—')}` đến `{player.get('last_sample_utc', '—')}`; termination được ghi nhận lúc `{player.get('termination_observed_at_utc', '—')}`. Scoped diagnosis ghi `{player.get('termination_reason', '—')}`.")
        jetsam_evidence = player.get("termination_evidence") if isinstance(player.get("termination_evidence"), Mapping) else None
        if jetsam_evidence and jetsam_evidence.get("matched"):
            evidence_source = jetsam_evidence.get("source", {}) if isinstance(jetsam_evidence.get("source"), Mapping) else {}
            evidence_name = evidence_source.get("relative_path", evidence_source.get("path", "player-jetsam-evidence.log"))
            lines.append(f"Raw unified-log evidence đã khớp PID `{jetsam_evidence.get('pid', player.get('pid', '—'))}` với `OS_REASON_JETSAM` tại `{evidence_name}:line {jetsam_evidence.get('line_number', '—')}`; SHA-256 `{jetsam_evidence.get('sha256', '—')}`. Đây là line evidence gốc đã được xác nhận.")
        else:
            lines.append("Raw unified-log evidence chưa có line khớp trong evidence root; report giữ giới hạn này rõ ràng.")
        lines.append(f"QEMU/runtime PID `{runtime.get('pid', '—')}` còn sample đến `{runtime.get('last_sample_utc', '—')}`. Vì vậy các guest timing sau khi player chết vẫn có giá trị workload-local, nhưng không được gọi là onscreen performance.")
        host_resources = execution_validity.get("host_resources") if isinstance(execution_validity.get("host_resources"), Mapping) else None
        if host_resources:
            lines.append("")
            lines.append(f"`host-resources.json`: status **{host_resources.get('status', '—')}**, duration **{fmt(host_resources.get('duration_seconds'))} s**, process observer failure: `{host_resources.get('failure', '—')}`. Đây là resource context có giới hạn, không phải GPU utilization proof.")
        lines.append("")
        lines.append("Guest-only aggregate groups:")
        lines.append("")
        lines.append(f"- headless groups: **{len(android_guest_aggregates)}**")
        lines.append(f"- pre-observer groups: **{len(android_pre_observer_aggregates)}**")
        lines.append(f"- straddled groups: **{len(android_straddled_aggregates)}**")
        lines.append("")
    if input_response:
        lines.append("Input response là phép đo software RuntimeBridge từ **END của cặp DOWN/UP đã flush qua stdin** tới feedback marker đầu tiên được copy và decode. Nó chạy cùng một screenshot observer bổ sung, không bao gồm ngón tay vật lý, scan-out của màn hình Mac, hay so sánh với Apple Virtualization.")
        lines.append("")
        command_stats = input_response.get("software_input_to_capture_ms", {})
        lines.append("### Software input → captured feedback")
        lines.append("")
        lines.append("| samples | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) |")
        lines.append("|---:|---:|---:|---:|---:|")
        lines.append(f"| {input_response.get('received_samples', '—')} | {fmt(command_stats.get('p50'))} | {fmt(command_stats.get('p95'))} | {fmt(command_stats.get('p99'))} | {fmt(command_stats.get('max'))} |")
        lines.append("")
        lines.append("Các giá trị này là capture response software, không phải physical input-to-photon latency.")
        if input_binding:
            lines.append("")
            lines.append(f"Binding riêng của session `{input_binding.get('session_epoch', '—')}` xác nhận guest touch-down **{input_binding.get('guest_touch_down_events', '—')}**, host feedback **{input_binding.get('host_feedback_samples', '—')}**, toggle khớp theo thứ tự: **{input_binding.get('all_toggles_match_in_order', '—')}**, tọa độ khớp trong 1 px: **{input_binding.get('all_touches_match_command_coordinates_within_one_pixel', '—')}**. Posthoc run-id verification: `{input_binding.get('posthoc_run_id_verification', '—')}`. Đây là input baseline ở session riêng, không bị gộp vào split player PID ở trên.")
    if capture_only:
        lines.append("")
        lines.append("### Capture-only observer")
        lines.append("")
        lines.append("Capture-only chạy song song production player trong 30 giây, không gửi input và không có ADB input stall. Throughput này được giữ riêng, không gộp với input-response run.")
        lines.append("")
        lines.append("| raw capture FPS | unique marker FPS | raw frames | unique markers | MMAP copy p95 (ms) | copy/decode/ACK flush p95 (ms) |")
        lines.append("|---:|---:|---:|---:|---:|---:|")
        lines.append(f"| {fmt(capture_only.get('raw_capture_fps'))} | {fmt(capture_only.get('unique_marker_observation_fps'))} | {capture_only.get('raw_capture_frame_count', '—')} | {capture_only.get('unique_marker_count', '—')} | {fmt(capture_only.get('mmap_copy_ms', {}).get('p95') if isinstance(capture_only.get('mmap_copy_ms'), Mapping) else None)} | {fmt(capture_only.get('header_copy_decode_to_ack_flush_ms', {}).get('p95') if isinstance(capture_only.get('header_copy_decode_to_ack_flush_ms'), Mapping) else None)} |")
        lines.append("")
        lines.append("Đây là tốc độ của secondary observer MMAP/copy path, không phải Android presented FPS, không phải game FPS và không phải tốc độ scan-out của cửa sổ Mac.")
        lines.append("")
    lines.append("## Native Metal reference")
    lines.append("")
    if native_groups:
        lines.append("Các percentile dưới đây được tính lại từ toàn bộ mảng raw của từng nhóm; `range` được giữ theo từng run để lộ jitter, thay vì lấy trung bình các percentile.")
        lines.append("")
        lines.append("| iterations | runs | CPU wall p50 (ms) | p95 | p99 | range (ms) | Metal GPU timer p50 (ms) | p95 | p99 |")
        lines.append("|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
        for group in native_groups:
            combined = group.get("combined", {})
            cpu = combined.get("cpu_wall_ms", {})
            gpu = combined.get("gpu_timer_ms", {})
            lines.append(
                f"| {group.get('iterations')} | {group.get('run_count')} | {fmt(cpu.get('p50'))} | {fmt(cpu.get('p95'))} | {fmt(cpu.get('p99'))} | {fmt_range(cpu.get('range'))} | {fmt(gpu.get('p50'))} | {fmt(gpu.get('p95'))} | {fmt(gpu.get('p99'))} |"
            )
    else:
        lines.append("Chưa có native offscreen group hoàn chỉnh để lập bảng.")
    lines.append("")
    lines.append("### Native visible presentation (formal runs)")
    lines.append("")
    if native_visible:
        lines.append("FPS dưới đây được tính lại từ các `presentedTimeSeconds` dương, đã loại timestamp trùng. `reported_actual_presented_fps` chỉ được giữ để đối chiếu.")
        lines.append("")
        lines.append("| file | iterations | unique presented timestamps | recomputed presented FPS | reported FPS | support |")
        lines.append("|---|---:|---:|---:|---:|---|")
        for run in native_visible:
            presentation = run.get("presentation", {})
            source = run.get("source", {})
            name = source.get("relative_path", source.get("path", "—")) if isinstance(source, Mapping) else "—"
            lines.append(
                f"| `{name}` | {run.get('iterations', '—')} | {presentation.get('raw_positive_unique_presented_time_count', '—')} | {fmt(presentation.get('recomputed_actual_presented_fps'))} | {fmt(presentation.get('reported_actual_presented_fps'))} | {presentation.get('support', '—')} |"
            )
    else:
        lines.append("Chưa có native visible formal presentation run.")
    if native_visible_selfcheck:
        lines.append("")
        lines.append("### Native visible presentation selfcheck")
        lines.append("")
        lines.append("Selfcheck ngắn được giữ riêng, không tính vào formal visible-run count hoặc formal presentation table.")
        lines.append("")
        lines.append("| file | iterations | unique presented timestamps | recomputed presented FPS | reported FPS | support |")
        lines.append("|---|---:|---:|---:|---:|---|")
        for run in native_visible_selfcheck:
            presentation = run.get("presentation", {})
            source = run.get("source", {})
            name = source.get("relative_path", source.get("path", "—")) if isinstance(source, Mapping) else "—"
            lines.append(
                f"| `{name}` | {run.get('iterations', '—')} | {presentation.get('raw_positive_unique_presented_time_count', '—')} | {fmt(presentation.get('recomputed_actual_presented_fps'))} | {fmt(presentation.get('reported_actual_presented_fps'))} | {presentation.get('support', '—')} |"
            )
    lines.append("")
    lines.append("## Android workload")
    lines.append("")
    if android_aggregates:
        lines.append("`gpu` dùng khoảng draw completion hoặc submission tùy `finish`. `scroll` dùng `FrameMetrics.TOTAL_DURATION`; deadline được đọc từ raw `DEADLINE` riêng, không áp một ngưỡng 16.67 ms giả định.")
        lines.append("")
        lines.append("| mode | iterations | finish | runs | metric p50 (ms) | p95 | p99 | per-run p95 range (ms) | deadline miss / samples | positive deadline overrun p95 / max (ms) |")
        lines.append("|---|---:|:---:|---:|---:|---:|---:|---:|---:|---:|")
        for group in android_aggregates:
            combined = group.get("combined", {})
            metric = combined.get("draw_interval_ms", {}) if group.get("mode") in ("gpu", "gpu-async") else combined.get("frame_metrics_total_duration_ms", {})
            miss = group.get("deadline_miss_count", 0)
            samples = group.get("deadline_sample_count", 0)
            lines.append(
                f"| {group.get('mode')} | {group.get('iterations')} | {group.get('finish_each_frame')} | {group.get('run_count')} | {fmt(metric.get('p50'))} | {fmt(metric.get('p95'))} | {fmt(metric.get('p99'))} | {fmt_range(group.get('per_run_selected_metric_p95_range_ms'))} | {miss} / {samples} | {fmt(group.get('positive_deadline_overrun_p95_ms'))} (max {fmt(group.get('positive_deadline_overrun_max_ms'))}) |"
            )
    else:
        lines.append("Chưa có group Android hoàn chỉnh để lập bảng.")
    lines.append("")
    if android_non_onscreen_aggregates:
        lines.append("### Guest-only and otherwise non-onscreen groups")
        lines.append("")
        lines.append("Các group dưới đây vẫn giữ percentile từ raw guest samples, nhưng chúng không được diễn giải là performance của cửa sổ Android trên màn hình Mac.")
        lines.append("")
        lines.append("| execution context | mode | iterations | finish | runs | metric p50 (ms) | p95 | p99 | per-run p95 range (ms) | deadline miss / samples |")
        lines.append("|---|---|---:|:---:|---:|---:|---:|---:|---:|---:|")
        for group in android_non_onscreen_aggregates:
            combined = group.get("combined", {})
            metric = combined.get("draw_interval_ms", {}) if group.get("mode") in ("gpu", "gpu-async") else combined.get("frame_metrics_total_duration_ms", {})
            miss = group.get("deadline_miss_count", 0)
            samples = group.get("deadline_sample_count", 0)
            lines.append(
                f"| {group.get('execution_context_label', group.get('execution_context', '—'))} | {group.get('mode')} | {group.get('iterations')} | {group.get('finish_each_frame')} | {group.get('run_count')} | {fmt(metric.get('p50'))} | {fmt(metric.get('p95'))} | {fmt(metric.get('p99'))} | {fmt_range(group.get('per_run_selected_metric_p95_range_ms'))} | {miss} / {samples} |"
            )
        lines.append("")
    if comparisons:
        lines.append("## Boundary-aligned comparison")
        lines.append("")
        lines.append("Đây là bảng chẩn đoán wall-completion gần boundary: Android `glDrawArrays → glFinish` so với native `drawPrimitives → commit/waitUntilCompleted`. Native p50/p95/p99 được tính từ pooled raw samples cùng cách với bảng Native Metal reference; per-run p95 range vẫn được giữ để thể hiện run-to-run variation. Nó không so Android với Metal GPU timer và không phải tiêu chí chấp nhận native parity.")
        lines.append("")
        lines.append("| iterations | Android p50 (ms) | native p50 pooled raw (ms) | ratio p50 | Android p95 (ms) | native p95 pooled raw (ms) | ratio p95 | native per-run p95 range (ms) |")
        lines.append("|---:|---:|---:|---:|---:|---:|---:|---:|")
        for item in comparisons:
            android_metric = item.get("android", {})
            native_pooled = item.get("native_pooled_cpu_wall_ms", {})
            lines.append(f"| {item.get('iterations')} | {fmt(android_metric.get('p50'))} | {fmt(native_pooled.get('p50') if isinstance(native_pooled, Mapping) else None)} | {fmt(item.get('ratio_android_p50_to_native_p50'))} | {fmt(android_metric.get('p95'))} | {fmt(native_pooled.get('p95') if isinstance(native_pooled, Mapping) else None)} | {fmt(item.get('ratio_android_p95_to_native_p95'))} | {fmt_range(item.get('native_per_run_p95_range_ms'))} |")
        lines.append("")
    if host:
        lines.append("## Desktop contention context")
        lines.append("")
        lines.append("Người dùng đã chọn giữ các ứng dụng hiện tại chạy trong lúc đo. Vì vậy đây là số đo trên desktop đang có tải, không phải lab cô lập; context dưới đây dùng để đọc jitter và swap pressure, không dùng để loại bỏ các mẫu.")
        memory = host.get("memory") if isinstance(host.get("memory"), Mapping) else {}
        swap_delta = memory.get("swap_delta_after_10s", {}) if isinstance(memory, Mapping) else {}
        swapins = swap_delta.get("Swapins", {}) if isinstance(swap_delta, Mapping) else {}
        swapouts = swap_delta.get("Swapouts", {}) if isinstance(swap_delta, Mapping) else {}
        lines.append("")
        lines.append(f"`vm_stat` page size: **{memory.get('page_size_bytes', '—')} bytes**. Trong cửa sổ quan sát 10 giây, swap-in: **{fmt(swapins.get('mebibytes'))} MiB** ({swapins.get('pages', '—')} pages), swap-out: **{fmt(swapouts.get('mebibytes'))} MiB** ({swapouts.get('pages', '—')} pages). Đây là một nhiễu desktop đáng kể cần giữ trong diễn giải.")
        resource = host.get("resource") if isinstance(host.get("resource"), Mapping) else {}
        observations = resource.get("selected_observations", []) if isinstance(resource, Mapping) else []
        if observations:
            lines.append("")
            lines.append("Snapshot resource context:")
            lines.append("")
            for observation in observations[:12]:
                lines.append(f"- `{observation}`")
    if frametimeline:
        lines.append("")
        lines.append("## FrameTimeline diagnostic (separate instrumented session)")
        lines.append("")
        lines.append(f"Trace này giữ **{frametimeline.get('app_layer_rows', '—')}** app-layer TX rows, unique slice IDs **{frametimeline.get('unique_actual_slice_ids', '—')}**, trong tail **{fmt(frametimeline.get('retained_app_span_seconds'))} s** của trace cấu hình 30 s. Ring buffer đã overwrite **{fmt(frametimeline.get('ring_buffer_mebibytes_overwritten'))} MiB** ({frametimeline.get('ring_buffer_chunks_overwritten', '—')} chunks), nên không được gọi là full 30-second sample.")
        groups = frametimeline.get("row_groups") if isinstance(frametimeline.get("row_groups"), list) else []
        if groups:
            lines.append("")
            lines.append("| jank type | present type | rows |")
            lines.append("|---|---|---:|")
            for group in groups:
                if isinstance(group, Mapping):
                    lines.append(f"| {group.get('jank_type', '—')} | {group.get('present_type', '—')} | {group.get('count', '—')} |")
        lines.append("")
        lines.append("`Prediction Error, Buffer Stuffing` mô tả timeline virtual-compositor; con số 781 không có nghĩa là 781 GPU misses. Đây là diagnostic riêng của session2 và không tạo SurfaceView presented-FPS assertion.")
    excluded = analysis.get("excluded_live_fps_artifacts") if isinstance(analysis.get("excluded_live_fps_artifacts"), list) else []
    if excluded:
        lines.append("")
        lines.append("## Excluded runtime status observations")
        lines.append("")
        lines.append("`player-status-observations.json` được giữ làm lifecycle evidence nhưng loại khỏi mọi FPS calculation: status timestamp/counter bị đóng băng, không phải live stream.")
    lines.append("")
    lines.append("## Diễn giải")
    lines.append("")
    lines.append("Các tỷ lệ Android/native trong `analysis.json` chỉ là chẩn đoán trên boundary gần nhau. Không có tiêu chí chấp nhận native parity ở đây, và bộ đo này chưa phải là baseline Apple Virtualization chạy Android. Cấu hình attachment khác nhau (Android preflight RGBA8/depth24/stencil8/samples0; native rgba8Unorm/depth32Float/no-stencil/sampleCount1), compiler/codegen GLES/ANGLE và Metal khác nhau, ANGLE translation, queueing, thermal state, swap pressure và đường capture đều có thể tạo nhiễu. Cùng shader contract không có nghĩa là cùng compiler hoặc cùng machine code.")
    lines.append("")
    lines.append("Nguồn phương pháp: [Android FrameTimingMetric](https://developer.android.com/reference/androidx/benchmark/macro/FrameTimingMetric), [Android FrameMetrics](https://developer.android.com/reference/android/view/FrameMetrics), [Perfetto FrameTimeline](https://perfetto.dev/docs/data-sources/frametimeline), [Metal GPU timestamps](https://developer.apple.com/documentation/metal/mtlcommandbuffer/gpustarttime).")
    lines.append("")
    return "\n".join(lines)


def fmt(value: Any) -> str:
    return "—" if not finite_number(value) else f"{float(value):.3f}"


def fmt_range(value: Any) -> str:
    if not isinstance(value, Mapping) or not finite_number(value.get("min")) or not finite_number(value.get("max")):
        return "—"
    return f"{float(value['min']):.3f}–{float(value['max']):.3f}"


def analyze(root: Path, android_paths: Sequence[Path] = ()) -> dict[str, Any]:
    root = root.expanduser().resolve()
    native_runs: list[dict[str, Any]] = []
    native_vectors: dict[int, dict[str, list[list[float]]]] = {}
    native_files: list[dict[str, Any]] = []
    for path in sorted((root / "NativeReference" / "formal").glob("offscreen-i*-r*.json")):
        payload = read_json(path)
        if not isinstance(payload, Mapping):
            continue
        run = native_run(path, payload)
        native_runs.append(run)
        native_files.append(run["source"])
        iteration = run.get("iterations")
        if isinstance(iteration, int):
            vectors = native_vectors.setdefault(iteration, {"cpu_wall_ms": [], "gpu_timer_ms": [], "frame_interval_ms": []})
            raw_vectors = raw_native_vectors(payload)
            for key, values in raw_vectors.items():
                vectors[key].append(values)
    native_visible: list[dict[str, Any]] = []
    native_visible_selfcheck: list[dict[str, Any]] = []
    for path in sorted((root / "NativeReference" / "formal").glob("visible*.json")):
        payload = read_json(path)
        if isinstance(payload, Mapping):
            run = native_visible_run(path, payload, root)
            if path.name.startswith("visible-selfcheck-"):
                run["scope"] = "selfcheck"
                native_visible_selfcheck.append(run)
            else:
                run["scope"] = "formal"
                native_visible.append(run)
    native_groups: list[dict[str, Any]] = []
    for iterations, vectors in sorted(native_vectors.items()):
        native_groups.append({"iterations": iterations, "run_count": len(vectors["cpu_wall_ms"]),
                              "combined": {key: aggregate_stat_vectors(values) for key, values in vectors.items()}})
    android_reports, android_runs = load_android(root, android_paths)
    attach_android_vectors(android_runs, root)
    execution_validity = load_execution_validity(root)
    annotate_android_execution_context(android_runs, execution_validity)
    android_aggregates = aggregate_android(android_runs)
    onscreen_android_aggregates = [
        aggregate for aggregate in android_aggregates
        if is_onscreen_baseline_context(aggregate.get("execution_context"))
    ]
    guest_only_android_aggregates = [
        aggregate for aggregate in android_aggregates
        if is_guest_only_context(aggregate.get("execution_context"))
    ]
    pre_observer_android_aggregates = [
        aggregate for aggregate in android_aggregates
        if aggregate.get("execution_context") == EXECUTION_CONTEXT_PRE_OBSERVER
    ]
    straddled_android_aggregates = [
        aggregate for aggregate in android_aggregates
        if is_straddled_context(aggregate.get("execution_context"))
    ]
    android_clean = strip_private_vectors(android_runs)
    input_response = load_input_response(root)
    input_workload_binding = load_input_workload_binding(root)
    capture_only = load_capture_only(root)
    frametimeline = load_frametimeline_analysis(root)
    preflight_contract = load_preflight_contract(root)
    host_context = load_host_context(root)
    idle_display = None
    idle_path = root / "idle-display-secondary.json"
    if idle_path.is_file():
        payload = read_json(idle_path)
        if isinstance(payload, Mapping):
            idle_display = {"source": source_record(idle_path, root), "scope": "idle secondary observer baseline", "payload": payload}
    analysis: dict[str, Any] = {
        "schema": SCHEMA,
        "generated_at_utc": utc_now(),
        "evidence_root": str(root),
        "coverage": {
            "native_offscreen": bool(native_runs),
            "native_visible": bool(native_visible or native_visible_selfcheck),
            "native_visible_formal": bool(native_visible),
            "android_reports": bool(android_reports),
            "android_runs": bool(android_runs),
            "input_response": input_response is not None,
            "capture_only": capture_only is not None,
            "frametimeline": frametimeline is not None,
            "perfetto": bool(discover_perfetto(root, android_reports).get("files")),
            "gpu_preflight": preflight_contract is not None,
            "host_context": host_context is not None,
            "execution_validity": execution_validity is not None,
            "input_workload_binding": input_workload_binding is not None,
        },
        "native": {
            "offscreen_runs": native_runs,
            "offscreen_aggregates": native_groups,
            "visible_runs": native_visible,
            "visible_selfcheck_runs": native_visible_selfcheck,
            "measurement_scope": "Standalone matched-shader Metal reference; offscreen CPU wall and Metal GPU timer are separate.",
        },
        "android": {
            "reports": android_reports,
            "runs": android_clean,
            "aggregates": strip_private_vectors(android_aggregates),
            "onscreen_baseline_aggregates": strip_private_vectors(onscreen_android_aggregates),
            "guest_only_aggregates": strip_private_vectors(guest_only_android_aggregates),
            "pre_observer_aggregates": strip_private_vectors(pre_observer_android_aggregates),
            "straddled_aggregates": strip_private_vectors(straddled_android_aggregates),
            "guest_only_runs": strip_private_vectors([
                run for run in android_runs if is_guest_only_context(run.get("execution_context"))
            ]),
            "execution_validity": execution_validity,
            "measurement_scope": "PerformanceProbe raw arrays; FrameMetrics/Choreographer are diagnostic callbacks, GPU draw arrays are workload-local.",
        },
        "input_response": input_response,
        "input_workload_binding": input_workload_binding,
        "execution_validity": execution_validity,
        "capture_only": capture_only,
        "frametimeline": frametimeline,
        "display_observer_baseline": idle_display,
        "excluded_live_fps_artifacts": (
            [{"source": source_record(root / "player-status-observations.json", root),
              "reason": "stale lifecycle snapshot; status counter is frozen and not a live stream"}]
            if (root / "player-status-observations.json").is_file() else []
        ),
        "perfetto": discover_perfetto(root, android_reports),
        "host_context": host_context,
        "comparison_contract": {
            "android_preflight": preflight_contract,
            "native_reference": {
                "color_format": "rgba8Unorm",
                "depth_format": "depth32Float",
                "stencil_format": "none",
                "sample_count": 1,
                "depth_test_enabled": False,
                "scope": "Native reference workload contract; raw native files remain immutable.",
            },
        },
    }
    # Comparisons are intentionally restricted to the player-observed slice.
    # Headless and straddled guest timings remain in their own groups above.
    analysis["comparisons"] = build_comparisons(
        native_runs, android_runs, onscreen_android_aggregates, native_groups
    )
    return analysis


def self_test() -> None:
    assert math.isclose(float(stats([1, 2, 3, 4], "ms")["p95"]), 3.85)
    assert stats([], "ms")["count"] == 0
    raw = {"mode": "scroll", "frame_metrics": {"measured": [{"total_duration_ns": 40_000_000, "draw_duration_ns": 1_000_000, "swap_buffers_duration_ns": 2_000_000, "gpu_duration_ns": 3_000_000, "deadline_ns": 16_666_666}], "scope": "Window FrameMetrics"}, "frame_intervals": {"measured": [{"interval_ns": 16_666_666}], "scope": "callback only"}}
    record = {"mode": "scroll", "iterations": 0, "finish_each_frame": True, "result": {"status": "complete", "surface": {"width": 1600, "height": 900}}}
    import tempfile
    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory) / "samples.json"
        path.write_text(json.dumps(raw), encoding="utf-8")
        result = android_run(path, record, Path(directory))
        attach_android_vectors([result], Path(directory))
        assert result["validation"]["deadline_miss_count"] == 1
        assert result["_vectors"]["frame_metrics_total_duration_ms"] == [40.0]
        assert aggregate_android([result])[0]["combined"]["frame_metrics_total_duration_ms"]["p50"] == 40.0
    print("analyze-performance-workloads.py self-test: PASS")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--plot", type=Path)
    parser.add_argument("--android-report", type=Path, action="append", default=[])
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args(argv)
    if args.self_test:
        self_test()
        return 0
    try:
        analysis = analyze(args.root, args.android_report)
        root = args.root.expanduser().resolve()
        output = args.output.expanduser().resolve() if args.output else root / "analysis.json"
        report = args.report.expanduser().resolve() if args.report else root / "REPORT.md"
        plot = args.plot.expanduser().resolve() if args.plot else root / "performance-wall-ms.svg"
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(analysis, indent=2, ensure_ascii=False, sort_keys=True) + "\n", encoding="utf-8")
        report.write_text(report_markdown(analysis), encoding="utf-8")
        plot_written = make_svg(analysis.get("comparisons", []), plot)
        print(json.dumps({"status": "complete", "analysis": str(output), "report": str(report), "plot": str(plot) if plot_written else None, "coverage": analysis["coverage"]}, indent=2, ensure_ascii=False))
        return 0
    except AnalysisError as error:
        print(f"analyze-performance-workloads: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
