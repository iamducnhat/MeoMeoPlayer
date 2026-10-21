#!/usr/bin/env python3
"""Analyze the bounded hardware-Metal surface validation evidence.

This is an offline evidence pass.  It does not launch an emulator, invoke
ADB, inspect the live desktop, or change any runtime state.  The formal
Android runs are qualified only when their runner outcome keeps the player
identity constant and the separate Metal observer proves continuous process
and session-epoch coverage.  A long soak is retained as its own diagnostic
population and is never pooled into the formal comparison.

The Android raw-array parser is shared with
``analyze-performance-workloads.py`` so percentile and deadline boundaries
remain identical to the qualified baseline analysis.
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import math
import os
from pathlib import Path
import re
import sys
from typing import Any, Mapping, Sequence


SCRIPT_DIR = Path(__file__).resolve().parent
BASE_SCRIPT = SCRIPT_DIR / "analyze-performance-workloads.py"
BASE_SPEC = importlib.util.spec_from_file_location("performance_analysis", BASE_SCRIPT)
if BASE_SPEC is None or BASE_SPEC.loader is None:
    raise RuntimeError(f"could not load shared analyzer: {BASE_SCRIPT}")
BASE = importlib.util.module_from_spec(BASE_SPEC)
BASE_SPEC.loader.exec_module(BASE)


SCHEMA = "meomeoplayer.native-surface-validation-analysis.v1"
DEFAULT_ROOT = Path(os.path.expanduser(
    "~/Library/Developer/MeoMeoPlayer/PerformanceValidation/20261019/native-surface-after"
))
DEFAULT_BASELINE = DEFAULT_ROOT.parent / "analysis.json"
FORMAL_REPORT_NAMES = ("android-matrix.json", "android-async.json")
SOAK_REPORT_NAMES = ("android-soak.json",)
ASYNC_DIAGNOSTIC_REPORT_NAMES = ("android-async-gpu32-90s.json",)
OBSERVER_NAMES = ("metal-player-observer.json", "observer-metal-player-observer.json")
BEFORE_POOL_OBSERVER_NAME = "before-pool-host-observer.json"
METAL_METRICS_NAME = "metal-metrics.json"
HOST_LOAD_NAME = "host-load-during-soak.json"
REJECTED_REPORT_NAMES = ("android-soak-rejected-missing-install-receipt.json",)
POST_DIAGNOSTIC_STALL_NAME = "post-diagnostic-display-stall.json"
PRESENTATION_FLAT_INTERVALS_NAME = "presentation-flat-intervals.json"
# observe-metal-player.py intentionally keeps only this many timestamps from
# each rolling metrics snapshot.  Rates must stay inside one such fragment.
OBSERVER_TIMESTAMP_FRAGMENT_CAP = 64


class AnalysisError(RuntimeError):
    pass


def finite_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def parse_timestamp(value: Any) -> dt.datetime | None:
    if finite_number(value):
        # Support Unix seconds and Swift's reference-date seconds for small
        # synthetic fixtures.  The real runner uses ISO UTC strings.
        number = float(value)
        for epoch in (dt.datetime(1970, 1, 1, tzinfo=dt.timezone.utc),
                      dt.datetime(2001, 1, 1, tzinfo=dt.timezone.utc)):
            try:
                candidate = epoch + dt.timedelta(seconds=number)
            except (OverflowError, ValueError):
                continue
            if dt.datetime(2000, 1, 1, tzinfo=dt.timezone.utc) <= candidate <= dt.datetime(2100, 1, 1, tzinfo=dt.timezone.utc):
                return candidate
        return None
    if not isinstance(value, str) or not value.strip():
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.strip().replace("Z", "+00:00"))
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


def read_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, json.JSONDecodeError) as error:
        raise AnalysisError(f"could not read JSON: {path}: {error}") from error


def source_record(path: Path, root: Path) -> dict[str, Any]:
    return BASE.source_record(path, root)


def first_value(mapping: Mapping[str, Any], *names: str) -> Any:
    """Return the first present value from the observer's schema aliases."""
    for name in names:
        if name in mapping:
            return mapping[name]
    return None


def compact_outcome(value: Any) -> dict[str, Any]:
    if not isinstance(value, Mapping):
        return {}
    return {
        key: value.get(key)
        for key in ("measurements_completed", "session_constant", "player_identity_constant", "performance_judgment")
        if key in value
    }


def report_outcome(report: Mapping[str, Any], record: Mapping[str, Any]) -> Mapping[str, Any]:
    candidate = record.get("outcome")
    if isinstance(candidate, Mapping):
        return candidate
    candidate = report.get("outcome")
    return candidate if isinstance(candidate, Mapping) else {}


def report_session_epoch(report: Mapping[str, Any], record: Mapping[str, Any]) -> Any:
    for value in (record.get("session_epoch"), record.get("runtime_epoch")):
        if isinstance(value, str) and value:
            return value
    session = report.get("session") if isinstance(report.get("session"), Mapping) else {}
    for key in ("epoch", "session_id", "session_epoch"):
        value = session.get(key)
        if isinstance(value, str) and value:
            return value
    return None


def identity_key(value: Any) -> tuple[Any, ...] | None:
    if not isinstance(value, Mapping):
        return None
    pid = value.get("pid")
    start = value.get("start_time", value.get("startTime"))
    executable = value.get("executable_path", value.get("executablePath"))
    if not finite_number(pid) or not isinstance(start, str) or not start:
        return None
    if not isinstance(executable, str) or not executable:
        return None
    # Scheduled observer samples intentionally omit the executable hash for
    # each tick; the final gate carries the hash.  PID + start identity +
    # canonical executable path is therefore the stable cross-sample key.
    return (int(pid), start, executable)


def observer_coverage(payload: Mapping[str, Any], path: Path, root: Path) -> dict[str, Any]:
    """Validate process and epoch continuity without claiming scan-out."""
    observations = payload.get("observations") if isinstance(payload.get("observations"), list) else []
    session = payload.get("session") if isinstance(payload.get("session"), Mapping) else {}
    expected_epoch = session.get("epoch")
    reasons: list[str] = []
    status = payload.get("status")
    # A long-running observer is deliberately stopped by the owner after the
    # requested coverage window. That is a valid terminal state when the
    # producer records the owner stop, proves the minimum soak was met, and
    # still emits the final identity gate. Do not accept an arbitrary
    # stopped/partial report: the final-gate and continuity checks below still
    # have to pass.
    owner_stopped_after_minimum_soak = (
        status == "stopped"
        and payload.get("stopped_by_owner") is True
        and payload.get("minimum_soak_seconds_met") is True
        and payload.get("stop_signal") in (2, "2", "SIGINT", "sigint")
    )
    status_accepted = status == "complete" or owner_stopped_after_minimum_soak
    status_scope = (
        "complete"
        if status == "complete"
        else "stopped_by_owner_after_minimum_soak"
        if owner_stopped_after_minimum_soak
        else "rejected"
    )
    if not status_accepted:
        reasons.append(f"observer status is {status!r}, expected 'complete' or an owner stop after minimum soak")
    failures = payload.get("failures") if isinstance(payload.get("failures"), list) else []
    if failures:
        reasons.append(f"observer recorded {len(failures)} failure(s)")
    if not observations:
        reasons.append("observer has no observations")
    if not isinstance(expected_epoch, str) or not expected_epoch:
        reasons.append("observer session epoch is missing")
    timestamps: list[dt.datetime] = []
    player_keys: list[tuple[Any, ...]] = []
    qemu_keys: list[tuple[Any, ...]] = []
    epoch_mismatches = 0
    missing_process_rows = 0
    counter_rows: list[dict[str, Any]] = []
    for observation in observations:
        if not isinstance(observation, Mapping):
            missing_process_rows += 1
            continue
        timestamp = parse_timestamp(observation.get("observed_at_utc", observation.get("observedAt")))
        if timestamp is None:
            reasons.append("observer observation timestamp is invalid")
        else:
            timestamps.append(timestamp)
        if expected_epoch is not None and observation.get("session_epoch") != expected_epoch:
            epoch_mismatches += 1
        player = observation.get("player")
        qemu = observation.get("qemu")
        player_key = identity_key(player)
        qemu_key = identity_key(qemu)
        player_metrics = player if isinstance(player, Mapping) else {}
        qemu_metrics = qemu if isinstance(qemu, Mapping) else {}
        if player_key is None or qemu_key is None:
            missing_process_rows += 1
        else:
            player_keys.append(player_key)
            qemu_keys.append(qemu_key)
        metrics = observation.get("metrics") if isinstance(observation.get("metrics"), Mapping) else {}
        counter_rows.append({
            "observed_at": timestamp,
            "player_rss_kib": first_value(player_metrics, "rss_kib", "rssKib"),
            "qemu_rss_kib": first_value(qemu_metrics, "rss_kib", "rssKib"),
            "player_physical_footprint_bytes": first_value(
                player_metrics, "physical_footprint_bytes", "physicalFootprintBytes"
            ),
            "player_physical_footprint_source": first_value(
                player_metrics, "physical_footprint_source", "physicalFootprintSource"
            ),
            "player_physical_footprint_unavailable_reason": first_value(
                player_metrics,
                "physical_footprint_unavailable_reason",
                "physicalFootprintUnavailableReason",
            ),
            "qemu_physical_footprint_bytes": first_value(
                qemu_metrics, "physical_footprint_bytes", "physicalFootprintBytes"
            ),
            "qemu_physical_footprint_source": first_value(
                qemu_metrics, "physical_footprint_source", "physicalFootprintSource"
            ),
            "qemu_physical_footprint_unavailable_reason": first_value(
                qemu_metrics,
                "physical_footprint_unavailable_reason",
                "physicalFootprintUnavailableReason",
            ),
            "metrics_status": first_value(metrics, "status"),
            "metrics_error": first_value(metrics, "error"),
            "metrics_errors": first_value(metrics, "errors"),
            "metrics_freshness_seconds": first_value(
                metrics, "freshness_seconds", "freshnessSeconds"
            ),
            "metrics_generated_age_seconds": first_value(
                metrics, "generated_age_seconds", "generatedAgeSeconds"
            ),
            "metrics_file_mtime_utc": first_value(
                metrics, "file_mtime_utc", "fileMtimeUTC", "fileMtimeUtc"
            ),
            "metrics_generated_at": first_value(
                metrics, "generated_at", "generatedAt"
            ),
            "presented": first_value(metrics, "presented", "presentedCount", "presented_count"),
            "unique_content_presented": first_value(
                metrics, "uniqueContentPresented", "unique_content_presented", "uniqueContentCount"
            ),
            # The observer now persists only points that were new since the
            # preceding observation.  Keep the old rolling-window aliases as
            # a compatibility fallback for historical observer artifacts.
            "new_presented_timestamps": first_value(
                metrics, "new_presented_timestamps", "newPresentedTimestamps", "new_presented_times", "newPresentedTimes"
            ),
            "new_unique_content_timestamps": first_value(
                metrics,
                "new_unique_content_timestamps", "newUniqueContentTimestamps",
                "new_unique_content_times", "newUniqueContentTimes",
            ),
            "recent_presented_times": first_value(
                metrics, "recent_presented_times", "recentPresentedTimes", "recentPresentedTimestamps"
            ),
            "recent_unique_content_times": first_value(
                metrics, "recent_unique_content_times", "recentUniqueContentTimes",
                "recentUniqueContentTimestamps",
            ),
            "reported_presented_window_fps": first_value(
                metrics, "reported_presented_window_fps", "presented_window_fps", "presentedWindowFPS"
            ),
            "reported_unique_content_presented_window_fps": first_value(
                metrics,
                "reported_unique_content_presented_window_fps",
                "unique_content_presented_window_fps",
                "uniqueContentPresentedWindowFPS",
            ),
            "texture_slots": first_value(metrics, "textureSlots", "texture_slots"),
            "texture_bytes": first_value(metrics, "textureBytes", "texture_bytes"),
            "staging_bytes": first_value(metrics, "stagingBytes", "staging_bytes"),
            "allocation_bytes": first_value(metrics, "allocationBytes", "allocation_bytes"),
            "width": first_value(metrics, "width"),
            "height": first_value(metrics, "height"),
        })
    if epoch_mismatches:
        reasons.append(f"{epoch_mismatches} observer observation(s) have an epoch mismatch")
    if missing_process_rows:
        reasons.append(f"{missing_process_rows} observer observation(s) lack complete player/QEMU identity")
    player_constant = bool(player_keys) and len(set(player_keys)) == 1
    qemu_constant = bool(qemu_keys) and len(set(qemu_keys)) == 1
    if not player_constant:
        reasons.append("observer player process identity is not constant")
    if not qemu_constant:
        reasons.append("observer QEMU process identity is not constant")
    final_gate = payload.get("final_gate") if isinstance(payload.get("final_gate"), Mapping) else {}
    final_epoch_ok = bool(expected_epoch) and final_gate.get("session_epoch") == expected_epoch
    if not final_gate:
        reasons.append("observer final gate is missing")
    elif not final_epoch_ok:
        reasons.append("observer final gate epoch does not match observer session")
    if final_gate and player_constant and identity_key(final_gate.get("player")) != player_keys[0]:
        reasons.append("observer final player identity does not match sampled identity")
    if final_gate and qemu_constant and identity_key(final_gate.get("qemu")) != qemu_keys[0]:
        reasons.append("observer final QEMU identity does not match sampled identity")
    timestamps.sort()
    coverage_start = timestamps[0] if timestamps else None
    coverage_end = timestamps[-1] if timestamps else None
    return {
        "source": source_record(path, root),
        "status": status,
        "status_accepted": status_accepted,
        "status_scope": status_scope,
        "stopped_by_owner": payload.get("stopped_by_owner") is True,
        "stop_signal": payload.get("stop_signal"),
        "session_epoch": expected_epoch,
        "observation_count": len(observations),
        "first_observation_utc": coverage_start.isoformat().replace("+00:00", "Z") if coverage_start else None,
        "last_observation_utc": coverage_end.isoformat().replace("+00:00", "Z") if coverage_end else None,
        "player_identity_constant": player_constant,
        "qemu_identity_constant": qemu_constant,
        "epoch_all_match": epoch_mismatches == 0 and bool(expected_epoch),
        "process_rows_complete": missing_process_rows == 0,
        "final_gate_epoch_match": final_epoch_ok,
        "successful": not reasons,
        "failure_reasons": reasons,
        "actual_duration_seconds": payload.get("actual_duration_seconds"),
        "minimum_soak_seconds_met": payload.get("minimum_soak_seconds_met"),
        "_counter_rows": counter_rows,
    }


def interval_coverage(run: Mapping[str, Any], observer: Mapping[str, Any]) -> dict[str, Any]:
    reasons: list[str] = []
    run_epoch = run.get("session_epoch")
    observer_epoch = observer.get("session_epoch")
    if not isinstance(run_epoch, str) or not run_epoch:
        reasons.append("run session epoch is missing")
    elif run_epoch != observer_epoch:
        reasons.append("run session epoch does not match observer epoch")
    started = parse_timestamp(run.get("started_at_utc"))
    finished = parse_timestamp(run.get("finished_at_utc"))
    coverage_start = parse_timestamp(observer.get("first_observation_utc"))
    coverage_end = parse_timestamp(observer.get("last_observation_utc"))
    interval_covered = False
    if started is None or finished is None:
        reasons.append("run start/finish timestamp is missing or invalid")
    elif coverage_start is None or coverage_end is None or started < coverage_start or finished > coverage_end:
        reasons.append("observer window does not cover the complete run interval")
    else:
        interval_covered = True
    return {
        "session_epoch_match": isinstance(run_epoch, str) and run_epoch == observer_epoch,
        "interval_covered": interval_covered,
        "successful": not reasons,
        "failure_reasons": reasons,
    }


def qualify_run(
    report: Mapping[str, Any], record: Mapping[str, Any], raw_path: Path | None,
    observer: Mapping[str, Any], phase: str,
) -> dict[str, Any]:
    outcome = report_outcome(report, record)
    reasons: list[str] = []
    if report.get("status") != "complete":
        reasons.append(f"report status is {report.get('status')!r}, expected 'complete'")
    if outcome.get("measurements_completed") is not True:
        reasons.append("outcome.measurements_completed is not true")
    if outcome.get("session_constant") is not True:
        reasons.append("outcome.session_constant is not true")
    if outcome.get("player_identity_constant") is not True:
        reasons.append("outcome.player_identity_constant is not true")
    if record.get("status") not in (None, "complete"):
        reasons.append(f"run status is {record.get('status')!r}")
    result = record.get("result") if isinstance(record.get("result"), Mapping) else {}
    if result.get("status") not in (None, "complete"):
        reasons.append(f"worker result status is {result.get('status')!r}")
    if raw_path is None or not raw_path.is_file():
        reasons.append("raw samples JSON is unavailable")
    if not observer.get("successful"):
        reasons.append("Metal observer coverage is not successful")
    coverage = interval_coverage({
        "session_epoch": report_session_epoch(report, record),
        "started_at_utc": record.get("started_at_utc"),
        "finished_at_utc": record.get("finished_at_utc"),
    }, observer)
    reasons.extend(coverage.get("failure_reasons", []))
    return {
        "phase": phase,
        "qualified": not reasons,
        "failure_reasons": list(dict.fromkeys(reasons)),
        "outcome": compact_outcome(outcome),
        "observer_coverage": coverage,
    }


def load_android_report(path: Path, root: Path, phase: str, observer: Mapping[str, Any]) -> tuple[dict[str, Any], list[dict[str, Any]]]:
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        raise AnalysisError(f"Android report is not an object: {path}")
    report = {
        "source": source_record(path, root),
        "schema": payload.get("schema"),
        "status": payload.get("status"),
        "outcome": compact_outcome(payload.get("outcome")),
        "requested": payload.get("requested"),
        "errors": payload.get("errors", []),
        "phase": phase,
    }
    records = payload.get("runs") if isinstance(payload.get("runs"), list) else []
    runs: list[dict[str, Any]] = []
    for record in records:
        if not isinstance(record, Mapping):
            continue
        raw_path = BASE.resolve_path(record.get("raw_samples_json_path"), path.parent, root)
        run = BASE.android_run(raw_path, record, root)
        BASE.attach_android_vectors([run], root)
        run["phase"] = phase
        run["report_source"] = source_record(path, root)
        run["report_status"] = payload.get("status")
        run["record_status"] = record.get("status")
        run["session_epoch"] = report_session_epoch(payload, record)
        run["started_at_utc"] = record.get("started_at_utc")
        run["finished_at_utc"] = record.get("finished_at_utc")
        run["qualification"] = qualify_run(payload, record, raw_path, observer, phase)
        runs.append(run)
    report["run_count"] = len(runs)
    report["qualified_run_count"] = sum(1 for run in runs if run["qualification"]["qualified"])
    report["failed_run_count"] = len(runs) - report["qualified_run_count"]
    return report, runs


def aggregate_runs(runs: Sequence[Mapping[str, Any]], phase: str, qualified_only: bool) -> list[dict[str, Any]]:
    selected: list[dict[str, Any]] = []
    for source in runs:
        if qualified_only and not source.get("qualification", {}).get("qualified"):
            continue
        if not qualified_only and source.get("qualification", {}).get("qualified"):
            # The soak result below uses all raw runs in its own population;
            # this branch is not used for formal comparison.
            pass
        run = dict(source)
        # The shared aggregator uses context as part of its key.  The phase is
        # already a separate outer population here, so use one fixed context
        # to pool only selected runs inside this phase.
        run["execution_context"] = f"after_{phase}"
        selected.append(run)
    return BASE.strip_private_vectors(BASE.aggregate_android(selected))


def metric_for_group(group: Mapping[str, Any]) -> Mapping[str, Any]:
    combined = group.get("combined") if isinstance(group.get("combined"), Mapping) else {}
    key = "draw_interval_ms" if group.get("mode") in ("gpu", "gpu-async") else "frame_metrics_total_duration_ms"
    value = combined.get(key)
    return value if isinstance(value, Mapping) else {}


def compare_aggregates(baseline: Sequence[Mapping[str, Any]], after: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
    baseline_by_key = {
        (item.get("mode"), item.get("iterations"), item.get("finish_each_frame")): item
        for item in baseline
    }
    after_by_key = {
        (item.get("mode"), item.get("iterations"), item.get("finish_each_frame")): item
        for item in after
    }
    comparisons: list[dict[str, Any]] = []
    for key in sorted(set(baseline_by_key) | set(after_by_key), key=str):
        before = baseline_by_key.get(key)
        current = after_by_key.get(key)
        before_metric = metric_for_group(before) if before else {}
        after_metric = metric_for_group(current) if current else {}
        row: dict[str, Any] = {
            "mode": key[0], "iterations": key[1], "finish_each_frame": key[2],
            "baseline_present": before is not None, "after_present": current is not None,
            "baseline_run_count": before.get("run_count") if before else 0,
            "after_run_count": current.get("run_count") if current else 0,
            "baseline_metric": dict(before_metric), "after_metric": dict(after_metric),
            "baseline_per_run_p95_range_ms": before.get("per_run_selected_metric_p95_range_ms") if before else None,
            "after_per_run_p95_range_ms": current.get("per_run_selected_metric_p95_range_ms") if current else None,
        }
        for percentile_name in ("p50", "p95", "p99"):
            before_value = before_metric.get(percentile_name)
            after_value = after_metric.get(percentile_name)
            row[f"delta_{percentile_name}_ms"] = (
                float(after_value) - float(before_value)
                if finite_number(before_value) and finite_number(after_value) else None
            )
            row[f"ratio_{percentile_name}"] = BASE.ratio(after_value, before_value)
        comparisons.append(row)
    return comparisons


def counter_value(metrics: Mapping[str, Any], *names: str) -> int | None:
    for name in names:
        value = metrics.get(name)
        if isinstance(value, int) and not isinstance(value, bool) and value >= 0:
            return value
    return None


def numeric_times(value: Any) -> list[float]:
    if not isinstance(value, list):
        return []
    return [float(item) for item in value if finite_number(item) and float(item) > 0]


def deduplicated_times(values: Sequence[float]) -> list[float]:
    """Normalize timestamp fragments without retaining the raw arrays."""
    seen: set[float] = set()
    result: list[float] = []
    for value in values:
        if not finite_number(value) or float(value) <= 0:
            continue
        numeric = float(value)
        if numeric not in seen:
            seen.add(numeric)
            result.append(numeric)
    result.sort()
    return result


def collected_timestamp_fragments(
    rows: Sequence[Mapping[str, Any]],
    new_key: str,
    fallback_key: str,
) -> tuple[list[list[float]], bool]:
    """Collect per-observation timestamp fragments, with a legacy fallback.

    ``True`` indicates that at least one observation carried the new append-like
    field.  This distinction prevents a low-output session's intentionally empty
    append fields from being mistaken for a complete historical rolling window.

    The fragments must remain separate.  The observer intentionally keeps only a
    bounded tail of each metrics snapshot, so a count-over-span calculation over
    multiple fragments would silently treat omitted timestamps as a measured
    stall.  Rates are therefore computed only inside one fragment at a time.
    """
    new_field_seen = False
    fragments: list[list[float]] = []
    for row in rows:
        if new_key in row and row.get(new_key) is not None:
            new_field_seen = True
            fragment = deduplicated_times(numeric_times(row.get(new_key)))
            if fragment:
                fragments.append(fragment)
    if new_field_seen:
        return fragments, True
    latest = rows[-1] if rows else {}
    fragment = deduplicated_times(numeric_times(latest.get(fallback_key)))
    return ([fragment] if fragment else []), False


def latest_numeric(rows: Sequence[Mapping[str, Any]], key: str) -> float | None:
    for row in reversed(rows):
        value = row.get(key)
        if finite_number(value) and float(value) >= 0:
            return float(value)
    return None


def latest_integer(rows: Sequence[Mapping[str, Any]], key: str) -> int | None:
    value = latest_numeric(rows, key)
    if value is None or not value.is_integer():
        return None
    return int(value)


def observed_physical_footprint_summary(
    rows: Sequence[Mapping[str, Any]], process: str
) -> dict[str, Any]:
    """Summarize sampled libproc physical footprint, never a lifetime peak."""
    bytes_key = f"{process}_physical_footprint_bytes"
    source_key = f"{process}_physical_footprint_source"
    unavailable_key = f"{process}_physical_footprint_unavailable_reason"
    samples: list[tuple[dt.datetime, int]] = []
    sources: list[str] = []
    unavailable_reasons: list[str] = []
    for row in rows:
        value = row.get(bytes_key)
        timestamp = row.get("observed_at")
        if finite_number(value) and float(value) >= 0 and isinstance(timestamp, dt.datetime):
            samples.append((timestamp, int(value)))
        source = row.get(source_key)
        if isinstance(source, str) and source:
            sources.append(source)
        unavailable = row.get(unavailable_key)
        if isinstance(unavailable, str) and unavailable:
            unavailable_reasons.append(unavailable)
    samples.sort(key=lambda item: item[0])
    values = [float(value) for _, value in samples]
    unique_sources = list(dict.fromkeys(sources))
    unique_unavailable = list(dict.fromkeys(unavailable_reasons))
    summary: dict[str, Any] = {
        "available": bool(samples),
        "sample_count": len(samples),
        "observed_statistics": {
            **BASE.stats(values, "bytes"),
            "scope": "Observed process physical footprint samples from libproc; p50/p95/max are statistics of observed samples, not a lifetime peak or vmmap allocation.",
        },
        "source": unique_sources[0] if len(unique_sources) == 1 else (unique_sources if unique_sources else None),
        "source_values": unique_sources,
        "unavailable_reasons": unique_unavailable,
        "first_observed_at_utc": None,
        "last_observed_at_utc": None,
        "first_observed_bytes": None,
        "last_observed_bytes": None,
        "growth_bytes": None,
        "elapsed_seconds": None,
        "scope": "Observed samples only; this is separate from RSS and from sample/vmmap lifetime/peak diagnostics.",
    }
    if not samples:
        summary["observed_statistics"] = {
            "count": 0,
            "unit": "bytes",
            "p50": None,
            "p95": None,
            "max": None,
            "scope": "No observed physical footprint bytes were available; see unavailable_reasons.",
        }
        return summary
    first_time, first_value_bytes = samples[0]
    last_time, last_value_bytes = samples[-1]
    summary.update({
        "first_observed_at_utc": first_time.isoformat().replace("+00:00", "Z"),
        "last_observed_at_utc": last_time.isoformat().replace("+00:00", "Z"),
        "first_observed_bytes": first_value_bytes,
        "last_observed_bytes": last_value_bytes,
        "growth_bytes": last_value_bytes - first_value_bytes,
        "elapsed_seconds": (last_time - first_time).total_seconds(),
    })
    return summary


def counter_from_row(row: Mapping[str, Any]) -> tuple[int | None, str]:
    """Select the transport-frame counter without treating zero as missing."""
    unique = row.get("unique_content_presented")
    if isinstance(unique, int) and not isinstance(unique, bool) and unique >= 0:
        return unique, "transport_frame_sequence"
    presented = row.get("presented")
    if isinstance(presented, int) and not isinstance(presented, bool) and presented >= 0:
        return presented, "presented_counter"
    return None, "unavailable"


def reported_window_fps_from_row(row: Mapping[str, Any]) -> tuple[float | None, str | None]:
    """Read the observer's scalar window FPS as a diagnostic, not a live rate."""
    for key, source in (
        ("reported_unique_content_presented_window_fps", "unique_content_presented_window_fps"),
        ("reported_presented_window_fps", "presented_window_fps"),
    ):
        value = row.get(key)
        if finite_number(value) and float(value) >= 0:
            return float(value), source
    return None, None


def counter_windows(rows: Sequence[Mapping[str, Any]]) -> list[dict[str, Any]]:
    """Build adjacent observer counter windows, retaining zero-delta windows."""
    ordered = sorted(
        (row for row in rows if isinstance(row.get("observed_at"), dt.datetime)),
        key=lambda row: row["observed_at"],
    )
    windows: list[dict[str, Any]] = []
    for previous, current in zip(ordered, ordered[1:]):
        previous_time = previous["observed_at"]
        current_time = current["observed_at"]
        elapsed = (current_time - previous_time).total_seconds()
        previous_value, previous_source = counter_from_row(previous)
        current_value, current_source = counter_from_row(current)
        delta = (
            current_value - previous_value
            if previous_value is not None and current_value is not None
            else None
        )
        reported_previous, reported_source_previous = reported_window_fps_from_row(previous)
        reported_current, reported_source_current = reported_window_fps_from_row(current)
        source = current_source if current_source == previous_source else (
            f"{previous_source}->{current_source}"
        )
        valid = elapsed > 0 and delta is not None and delta >= 0
        windows.append({
            "start_observed_at": previous_time,
            "end_observed_at": current_time,
            "elapsed_seconds": elapsed,
            "counter_source": source,
            "first_value": previous_value,
            "last_value": current_value,
            "counter_delta": delta,
            "valid": valid,
            "zero_progress": bool(valid and delta == 0),
            "positive_progress": bool(valid and delta > 0),
            "regressed": bool(elapsed > 0 and delta is not None and delta < 0),
            "reported_window_fps": reported_current,
            "reported_window_fps_source": reported_source_current,
            "previous_reported_window_fps": reported_previous,
            "previous_reported_window_fps_source": reported_source_previous,
        })
    return windows


def _iso_datetime(value: Any) -> str | None:
    if not isinstance(value, dt.datetime):
        return None
    return value.isoformat().replace("+00:00", "Z")


def flat_progress_interval_summary(windows: Sequence[Mapping[str, Any]]) -> dict[str, Any]:
    """Summarize contiguous zero-delta windows without imposing an FPS threshold."""
    flat_windows = [
        window for window in windows
        if window.get("valid") is True and window.get("zero_progress") is True
    ]
    chains: list[dict[str, Any]] = []
    current: dict[str, Any] | None = None
    for window in flat_windows:
        start = window.get("start_observed_at")
        end = window.get("end_observed_at")
        elapsed = window.get("elapsed_seconds")
        if not isinstance(start, dt.datetime) or not isinstance(end, dt.datetime) or not finite_number(elapsed):
            continue
        if current is not None and current.get("end_observed_at") == start:
            current["end_observed_at"] = end
            current["seconds"] += float(elapsed)
            current["window_count"] += 1
        else:
            current = {
                "start_observed_at": start,
                "end_observed_at": end,
                "seconds": float(elapsed),
                "window_count": 1,
            }
            chains.append(current)

    def serialise(interval: Mapping[str, Any] | None) -> dict[str, Any] | None:
        if interval is None:
            return None
        return {
            "start_utc": _iso_datetime(interval.get("start_observed_at")),
            "end_utc": _iso_datetime(interval.get("end_observed_at")),
            "seconds": interval.get("seconds"),
            "window_count": interval.get("window_count"),
        }

    if not chains:
        return {
            "flat_window_count": 0,
            "interval_count": 0,
            "total_seconds": 0.0,
            "max_seconds": None,
            "first_interval": None,
            "last_interval": None,
            "max_interval": None,
            "scope": "Zero-delta counter windows only; no FPS threshold is applied.",
        }
    longest = max(chains, key=lambda interval: float(interval["seconds"]))
    return {
        "flat_window_count": len(flat_windows),
        "interval_count": len(chains),
        "total_seconds": sum(float(interval["seconds"]) for interval in chains),
        "max_seconds": float(longest["seconds"]),
        "first_interval": serialise(chains[0]),
        "last_interval": serialise(chains[-1]),
        "max_interval": serialise(longest),
        "scope": "Zero-delta counter windows only; no FPS threshold is applied.",
    }


def reported_scalar_fps_summary(windows: Sequence[Mapping[str, Any]]) -> dict[str, Any]:
    """Flag a repeated scalar during flat windows without calling it causal."""
    values = [
        float(window["reported_window_fps"])
        for window in windows
        if finite_number(window.get("reported_window_fps"))
    ]
    repeated_during_flat = [
        window for window in windows
        if window.get("valid") is True
        and window.get("zero_progress") is True
        and finite_number(window.get("reported_window_fps"))
        and finite_number(window.get("previous_reported_window_fps"))
        and float(window["reported_window_fps"]) == float(window["previous_reported_window_fps"])
    ]
    distinct = list(dict.fromkeys(values))
    return {
        "sample_count": len(values),
        "distinct_value_count": len(distinct),
        "first_value": values[0] if values else None,
        "last_value": values[-1] if values else None,
        "unchanged_during_zero_progress_window_count": len(repeated_during_flat),
        "stale_scalar_fps_suspected": len(repeated_during_flat) >= 2,
        "scope": "Observer-reported scalar window FPS only. A repeated value across zero-delta windows is a stale-scalar diagnostic flag, not a causal diagnosis or current presentation rate.",
    }


def presentation_progress_summary(rows: Sequence[Mapping[str, Any]]) -> dict[str, Any]:
    """Separate counter progress from process identity and metrics validity."""
    windows = counter_windows(rows)
    valid = [window for window in windows if window.get("valid") is True]
    positive = [window for window in valid if window.get("positive_progress") is True]
    flat = [window for window in valid if window.get("zero_progress") is True]
    regressed = [window for window in windows if window.get("regressed") is True]
    invalid = len(windows) - len(valid)
    elapsed = sum(float(window["elapsed_seconds"]) for window in valid if finite_number(window.get("elapsed_seconds")))
    total_delta = sum(int(window["counter_delta"]) for window in valid if isinstance(window.get("counter_delta"), int))
    flat_intervals = flat_progress_interval_summary(windows)
    if not valid:
        status = "insufficient_counter_coverage"
    elif regressed:
        status = "counter_regression_or_invalid"
    elif flat:
        status = "flat_or_limited_progress"
    else:
        status = "positive_progress"
    first_valid = valid[0] if valid else {}
    last_valid = valid[-1] if valid else {}
    return {
        "status": status,
        "continuous_presented_play_qualified": status == "positive_progress",
        "valid_window_count": len(valid),
        "positive_progress_window_count": len(positive),
        "zero_progress_window_count": len(flat),
        "regressed_window_count": len(regressed),
        "invalid_window_count": invalid,
        "counter_coverage_seconds": elapsed if elapsed > 0 else None,
        "total_counter_delta": total_delta if valid else None,
        "counter_rate_per_observed_second": total_delta / elapsed if elapsed > 0 else None,
        "first_counter_value": first_valid.get("first_value"),
        "last_counter_value": last_valid.get("last_value"),
        "flat_intervals": flat_intervals,
        "reported_scalar_fps": reported_scalar_fps_summary(windows),
        "scope": "Presentation counter progression between observer samples. Process identity and metrics snapshot validity are separate gates; this does not prove physical scan-out, screen visibility, or guest/game FPS.",
    }


def fps_from_times(values: Sequence[float]) -> float | None:
    ordered: list[float] = []
    seen: set[float] = set()
    for value in values:
        if not finite_number(value) or float(value) <= 0:
            continue
        value = float(value)
        if value not in seen:
            seen.add(value)
            ordered.append(value)
    ordered.sort()
    if len(ordered) < 2 or ordered[-1] <= ordered[0]:
        return None
    return (len(ordered) - 1) / (ordered[-1] - ordered[0])


def observer_metric_summary(coverage: Mapping[str, Any]) -> dict[str, Any]:
    rows = coverage.get("_counter_rows") if isinstance(coverage.get("_counter_rows"), list) else []
    all_counter_windows = counter_windows(rows)
    windows = [window for window in all_counter_windows if window.get("valid") is True]
    invalid_windows = len(all_counter_windows) - len(windows)
    last_windows = windows[-600:]
    total_delta = sum(float(item["counter_delta"]) for item in last_windows)
    total_seconds = sum(float(item["elapsed_seconds"]) for item in last_windows)
    fps_values = [
        float(item["counter_delta"]) / float(item["elapsed_seconds"])
        for item in last_windows
        if finite_number(item.get("counter_delta")) and finite_number(item.get("elapsed_seconds"))
        and float(item["elapsed_seconds"]) > 0
    ]
    progress = presentation_progress_summary(rows)
    metrics_status_values = [
        row.get("metrics_status") for row in rows if isinstance(row.get("metrics_status"), str)
    ]
    metrics_error_values = [
        row.get("metrics_error") for row in rows if row.get("metrics_error") not in (None, "", False)
    ]
    metrics_errors_total = sum(
        int(row["metrics_errors"])
        for row in rows
        if isinstance(row.get("metrics_errors"), int) and not isinstance(row.get("metrics_errors"), bool)
        and row["metrics_errors"] >= 0
    )
    freshness_values = [
        float(row["metrics_freshness_seconds"])
        for row in rows
        if finite_number(row.get("metrics_freshness_seconds")) and float(row["metrics_freshness_seconds"]) >= 0
    ]
    generated_age_values = [
        float(row["metrics_generated_age_seconds"])
        for row in rows
        if finite_number(row.get("metrics_generated_age_seconds")) and float(row["metrics_generated_age_seconds"]) >= 0
    ]
    observed_times = [row.get("observed_at") for row in rows]
    valid_observed_times = [value for value in observed_times if isinstance(value, dt.datetime)]
    timestamps_strictly_increasing = all(
        current > previous for previous, current in zip(valid_observed_times, valid_observed_times[1:])
    )
    metric_status_valid = bool(rows) and all(
        row.get("metrics_status") in (None, "valid") for row in rows
    )
    metrics_freshness = {
        "snapshot_count": len(rows),
        "status_counts": {status: metrics_status_values.count(status) for status in dict.fromkeys(metrics_status_values)},
        "invalid_status_count": sum(1 for status in metrics_status_values if status != "valid"),
        "error_field_count": len(metrics_error_values),
        "errors_total": metrics_errors_total,
        "freshness_seconds": BASE.stats(freshness_values, "seconds"),
        "generated_age_seconds": BASE.stats(generated_age_values, "seconds"),
        "observed_timestamps_strictly_increasing": timestamps_strictly_increasing,
        "snapshot_metadata_valid": metric_status_valid and not metrics_error_values and metrics_errors_total == 0,
        "scope": "Observer snapshot metadata and timestamps only; valid/fresh metadata does not assert that a Metal presentation counter advanced or that the window was physically visible.",
    }
    unique_fragments, has_new_unique = collected_timestamp_fragments(
        rows, "new_unique_content_timestamps", "recent_unique_content_times"
    )
    presented_fragments, has_new_presented = collected_timestamp_fragments(
        rows, "new_presented_timestamps", "recent_presented_times"
    )
    if unique_fragments:
        timestamp_source = "new_unique_content_timestamps" if has_new_unique else "recent_unique_content_times"
        timestamp_fragments = unique_fragments
    elif presented_fragments:
        timestamp_source = "new_presented_timestamps" if has_new_presented else "recent_presented_times"
        timestamp_fragments = presented_fragments
    else:
        timestamp_source = None
        timestamp_fragments = []
    latest_fragment = timestamp_fragments[-1] if timestamp_fragments else []
    fragment_fps = [rate for fragment in timestamp_fragments if (rate := fps_from_times(fragment)) is not None]
    # Keep counts for auditability, but never pool these fragments into one
    # rate: each observer snapshot retains at most a bounded tail.
    timestamp_points_total = len(deduplicated_times(
        [value for fragment in timestamp_fragments for value in fragment]
    ))
    timestamp_fragment_cap = max((len(fragment) for fragment in timestamp_fragments), default=0)
    reported_presented = latest_numeric(rows, "reported_presented_window_fps")
    reported_unique = latest_numeric(rows, "reported_unique_content_presented_window_fps")
    requested_storage = {
        "texture_slots": latest_integer(rows, "texture_slots"),
        "texture_bytes": latest_integer(rows, "texture_bytes"),
        "staging_bytes": latest_integer(rows, "staging_bytes"),
        "allocation_bytes": latest_integer(rows, "allocation_bytes"),
        "width": latest_integer(rows, "width"),
        "height": latest_integer(rows, "height"),
        "semantics": "requested pixel storage as textureSlots * textureBytes + textureSlots * stagingBytes (three texture plus three staging slots when textureSlots is 3); not Metal allocatedSize, drawable-pool residency, VRAM, or process physical memory",
    }
    player_rss_values = [
        float(row["player_rss_kib"])
        for row in rows
        if finite_number(row.get("player_rss_kib")) and float(row["player_rss_kib"]) >= 0
    ]
    return {
        "counter_delta_time_windows": {
            "all_valid_window_count": len(windows),
            "invalid_window_count": invalid_windows,
            "last_600_window_count": len(last_windows),
            "counter_source": last_windows[-1].get("counter_source") if last_windows else None,
            "total_counter_delta_last_600": total_delta if last_windows else None,
            "elapsed_seconds_last_600": total_seconds if last_windows else None,
            "weighted_fps_last_600": (total_delta / total_seconds) if total_seconds > 0 else None,
            "latest_window_fps": (
                float(last_windows[-1]["counter_delta"]) / float(last_windows[-1]["elapsed_seconds"])
                if last_windows and float(last_windows[-1].get("elapsed_seconds", 0)) > 0 else None
            ),
            "min_window_fps": min(fps_values) if fps_values else None,
            "max_window_fps": max(fps_values) if fps_values else None,
            "scope": "Transport-frame sequence counter delta divided by observed time window; last 600 valid windows, no global percentile. Zero-delta valid windows remain in this population with rate 0; this is not guest/game FPS.",
        },
        "presentation_progress": progress,
        "metrics_freshness": metrics_freshness,
        "recent_timestamp_window": {
            "source": timestamp_source if latest_fragment else None,
            "raw_timestamp_count_available": timestamp_points_total,
            # Compatibility alias retained for consumers of the earlier
            # report shape. It now means the size of the latest fragment, not
            # a pooled 600-point sample.
            "last_600_timestamp_count": len(latest_fragment),
            "last_fragment_timestamp_count": len(latest_fragment),
            "fragment_count": len(timestamp_fragments),
            "fragment_timestamp_count_max": timestamp_fragment_cap,
            "sampling_limit_per_observation": OBSERVER_TIMESTAMP_FRAGMENT_CAP,
            "fragment_fps_count": len(fragment_fps),
            "fps": fps_from_times(latest_fragment),
            "latest_fragment_fps": fps_from_times(latest_fragment),
            "min_fragment_fps": min(fragment_fps) if fragment_fps else None,
            "max_fragment_fps": max(fragment_fps) if fragment_fps else None,
            "first_timestamp": latest_fragment[0] if latest_fragment else None,
            "last_timestamp": latest_fragment[-1] if latest_fragment else None,
            "scope": "per-observation append-like new transport-frame timestamps only within the latest contiguous fragment, sourced from the Metal drawable presentedTime/lastPresentedTime boundary; fragments are not pooled because the observer retains a bounded tail; this is not guest/game FPS",
        },
        "reported_window_fps": {
            "presented": reported_presented,
            "unique_content_presented": reported_unique,
            "transport_frame_sequence": reported_unique,
            "scope": "latest retained scalar window FPS from the observer; uniqueContentPresented counts monotonic transport-frame sequences, not guest pixel/content uniqueness; separate from counter/timestamp diagnostics",
        },
        "requested_pixel_storage": requested_storage,
        "player_rss_kib": {
            **BASE.stats(player_rss_values, "KiB"),
            "scope": "ps RSS sampled for the selected player process by the observer; this is process RSS evidence, not Metal allocation, VRAM, or whole-system physical footprint",
        },
        "player_physical_footprint": observed_physical_footprint_summary(rows, "player"),
        "qemu_physical_footprint": observed_physical_footprint_summary(rows, "qemu"),
    }


def run_measurement_window(run: Mapping[str, Any]) -> tuple[dict[str, Any] | None, list[str]]:
    """Derive a warmup-excluded window anchored to one runner record.

    ``run.started_at_utc`` is recorded before the Android activity starts, so
    this is a conservative runner-relative boundary rather than a claim that
    the host observed the exact first guest draw.  The window is nevertheless
    bounded to that run and never borrows observer samples from its neighbors.
    """
    reasons: list[str] = []
    started = parse_timestamp(run.get("started_at_utc"))
    if started is None:
        return None, ["run start timestamp is missing or invalid"]
    warmup_ms = run.get("requested_warmup_ms")
    duration_ms = run.get("requested_duration_ms")
    warmup = float(warmup_ms) / 1_000.0 if finite_number(warmup_ms) and float(warmup_ms) >= 0 else None
    duration = float(duration_ms) / 1_000.0 if finite_number(duration_ms) and float(duration_ms) > 0 else None
    if warmup is None:
        reasons.append("requested warmup is missing or invalid")
        warmup = 0.0
    if duration is None:
        reasons.append("requested duration is missing or invalid")
    actual_ms = run.get("measured_elapsed_ms")
    elapsed = float(actual_ms) / 1_000.0 if finite_number(actual_ms) and float(actual_ms) > warmup * 1_000 else None
    if elapsed is None:
        if duration is None:
            return None, reasons + ["measured elapsed and requested duration are unavailable"]
        elapsed = warmup + duration
    measurement_start = started + dt.timedelta(seconds=warmup)
    measurement_end = started + dt.timedelta(seconds=elapsed)
    if measurement_end <= measurement_start:
        reasons.append("derived measurement window is empty")
        return None, reasons
    return {
        "run_started_at_utc": started.isoformat().replace("+00:00", "Z"),
        "measurement_start_utc": measurement_start.isoformat().replace("+00:00", "Z"),
        "measurement_end_utc": measurement_end.isoformat().replace("+00:00", "Z"),
        "warmup_seconds": warmup,
        "requested_duration_seconds": duration,
        "runner_elapsed_seconds": elapsed,
        "boundary_scope": "run.started_at_utc + requested warmup through runner elapsed endpoint; excludes warmup and post-run result collection",
    }, reasons


def observer_counter_segments(
    coverage: Mapping[str, Any], runs: Sequence[Mapping[str, Any]],
) -> list[dict[str, Any]]:
    """Segment observer counters to each warmup-excluded runner interval."""
    rows = coverage.get("_counter_rows") if isinstance(coverage.get("_counter_rows"), list) else []
    segments: list[dict[str, Any]] = []
    for run in runs:
        window, window_reasons = run_measurement_window(run)
        segment: dict[str, Any] = {
            "run_id": run.get("run_id"),
            "phase": run.get("phase"),
            "mode": run.get("mode"),
            "iterations": run.get("iterations"),
            "finish_each_frame": run.get("finish_each_frame"),
            "qualified": bool(run.get("qualification", {}).get("qualified")),
            "session_epoch": run.get("session_epoch"),
            "observer_session_epoch": coverage.get("session_epoch"),
            "observer_epoch_match": run.get("session_epoch") == coverage.get("session_epoch"),
            "window": window,
            "status": "unavailable" if window is None else "no_observer_samples",
            "failure_reasons": list(window_reasons),
            "presentation_progress": presentation_progress_summary([]),
            "continuous_presented_play_qualified": False,
        }
        if window is None:
            segments.append(segment)
            continue
        measurement_start = parse_timestamp(window["measurement_start_utc"])
        measurement_end = parse_timestamp(window["measurement_end_utc"])
        selected = [
            row for row in rows
            if isinstance(row.get("observed_at"), dt.datetime)
            and measurement_start is not None and measurement_end is not None
            and measurement_start <= row["observed_at"] <= measurement_end
        ]
        selected.sort(key=lambda row: row["observed_at"])
        segment["observer_sample_count"] = len(selected)
        if not selected:
            segment["failure_reasons"].append("observer has no sample inside the warmup-excluded run interval")
            segments.append(segment)
            continue
        first_row, last_row = selected[0], selected[-1]
        first_time, last_time = first_row["observed_at"], last_row["observed_at"]
        observed_seconds = (last_time - first_time).total_seconds()
        segment["observer_first_sample_utc"] = first_time.isoformat().replace("+00:00", "Z")
        segment["observer_last_sample_utc"] = last_time.isoformat().replace("+00:00", "Z")
        segment["observed_span_seconds"] = observed_seconds if observed_seconds > 0 else None
        segment["measurement_window_seconds"] = (
            (measurement_end - measurement_start).total_seconds()
            if measurement_start is not None and measurement_end is not None else None
        )
        unique_first = first_row.get("unique_content_presented")
        unique_last = last_row.get("unique_content_presented")
        presented_first = first_row.get("presented")
        presented_last = last_row.get("presented")
        source = "transport_frame_sequence"
        first_counter, last_counter = unique_first, unique_last
        if not isinstance(first_counter, int) or not isinstance(last_counter, int):
            source = "presented_counter"
            first_counter, last_counter = presented_first, presented_last
        delta = (
            last_counter - first_counter
            if isinstance(first_counter, int) and isinstance(last_counter, int) and last_counter >= first_counter
            else None
        )
        segment["presentation_counter"] = {
            "source": source,
            "first_value": first_counter if isinstance(first_counter, int) else None,
            "last_value": last_counter if isinstance(last_counter, int) else None,
            "delta": delta,
            "rate_per_observed_second": (
                delta / observed_seconds if delta is not None and observed_seconds > 0 else None
            ),
            "scope": "counter delta between observer samples inside this run's warmup-excluded interval; not guest/game FPS",
        }
        segment["presentation_progress"] = presentation_progress_summary(selected)
        segment["continuous_presented_play_qualified"] = segment["presentation_progress"][
            "continuous_presented_play_qualified"
        ]
        unique_fragments: list[list[float]] = []
        presented_fragments: list[list[float]] = []
        for row in selected:
            unique_fragment = deduplicated_times(numeric_times(row.get("new_unique_content_timestamps")))
            presented_fragment = deduplicated_times(numeric_times(row.get("new_presented_timestamps")))
            if unique_fragment:
                unique_fragments.append(unique_fragment)
            if presented_fragment:
                presented_fragments.append(presented_fragment)
        fragments = unique_fragments or presented_fragments
        fragment_source = "new_unique_content_timestamps" if unique_fragments else ("new_presented_timestamps" if presented_fragments else None)
        latest_fragment = fragments[-1] if fragments else []
        segment["timestamp_fragments"] = {
            "source": fragment_source,
            "observation_fragment_count": len(fragments),
            "unique_point_count": len(deduplicated_times([value for fragment in fragments for value in fragment])),
            "latest_fragment_point_count": len(latest_fragment),
            "latest_fragment_rate_per_second": fps_from_times(latest_fragment),
            "max_fragment_point_count": max((len(fragment) for fragment in fragments), default=0),
            "sampling_limit_per_observation": OBSERVER_TIMESTAMP_FRAGMENT_CAP,
            "scope": "per-observation timestamp fragment only; fragments are not pooled across omitted timestamps",
        }
        rss_values = [
            float(row["player_rss_kib"])
            for row in selected
            if finite_number(row.get("player_rss_kib")) and float(row["player_rss_kib"]) >= 0
        ]
        segment["player_rss_kib"] = {
            **BASE.stats(rss_values, "KiB"),
            "scope": "observer ps RSS samples for this player run interval; not physical memory footprint",
        }
        if not segment["observer_epoch_match"]:
            segment["failure_reasons"].append("run session epoch does not match observer epoch")
        if observed_seconds <= 0:
            segment["failure_reasons"].append("observer samples do not span positive time")
        segment["status"] = "measured" if not segment["failure_reasons"] else "partial"
        segments.append(segment)
    return segments


def load_observer(root: Path) -> dict[str, Any]:
    path = next((root / name for name in OBSERVER_NAMES if (root / name).is_file()), root / OBSERVER_NAMES[0])
    if not path.is_file():
        return {
            "source": source_record(path, root), "present": False,
            "successful": False, "failure_reasons": ["observer report is missing"],
        }
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return {
            "source": source_record(path, root), "present": True,
            "successful": False, "failure_reasons": ["observer report is not an object"],
        }
    result = observer_coverage(payload, path, root)
    result["present"] = True
    result.update(observer_metric_summary(result))
    # The observer embeds the rolling counters and timestamp fragments, while
    # the player-owned metrics artifact carries the stable surface/storage
    # configuration fields. Keep that artifact as a separately hashed source
    # and use it only to complete the storage snapshot; do not copy raw frame
    # arrays into the analysis output.
    metrics_path = root / METAL_METRICS_NAME
    if metrics_path.is_file():
        metrics_payload = read_json(metrics_path)
        if isinstance(metrics_payload, Mapping):
            result["metal_metrics"] = {
                "source": source_record(metrics_path, root),
                "schema": metrics_payload.get("schema"),
                "status": metrics_payload.get("status"),
                "generated_at": metrics_payload.get("generatedAt", metrics_payload.get("generated_at")),
            }
            storage = result.get("requested_pixel_storage")
            if not isinstance(storage, dict):
                storage = {}
                result["requested_pixel_storage"] = storage
            aliases = {
                "texture_slots": ("textureSlots", "texture_slots"),
                "texture_bytes": ("textureBytes", "texture_bytes"),
                "staging_bytes": ("stagingBytes", "staging_bytes"),
                "allocation_bytes": ("allocationBytes", "allocation_bytes"),
                "width": ("width",),
                "height": ("height",),
            }
            for output_key, names in aliases.items():
                current = storage.get(output_key)
                if current is not None:
                    continue
                value = first_value(metrics_payload, *names)
                if finite_number(value) and float(value) >= 0:
                    storage[output_key] = int(value) if float(value).is_integer() else float(value)
    return result


def load_separate_observer(root: Path, name: str, scope: str) -> dict[str, Any] | None:
    """Load an observer artifact that must never qualify formal Android runs."""
    path = root / name
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return {
            "source": source_record(path, root),
            "present": True,
            "successful": False,
            "eligible_for_formal_comparison": False,
            "matched_formal_a_b": False,
            "failure_reasons": ["separate observer report is not an object"],
            "scope": scope,
        }
    result = observer_coverage(payload, path, root)
    result["present"] = True
    result.update(observer_metric_summary(result))
    result["eligible_for_formal_comparison"] = False
    result["matched_formal_a_b"] = False
    result["scope"] = scope
    # Keep private datetime-bearing rows available only while deriving the
    # summary; separate observer artifacts are serialized in the public
    # analysis and must not leak those raw rows.
    result.pop("_counter_rows", None)
    return result


def load_baseline(path: Path) -> dict[str, Any]:
    if not path.is_file():
        return {
            "source": source_record(path, path.parent), "present": False,
            "qualified": False, "failure_reasons": ["qualified baseline analysis.json is missing"],
            "aggregates": [],
        }
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return {
            "source": source_record(path, path.parent), "present": True,
            "qualified": False, "failure_reasons": ["baseline analysis is not an object"],
            "aggregates": [],
        }
    coverage = payload.get("coverage") if isinstance(payload.get("coverage"), Mapping) else {}
    android = payload.get("android") if isinstance(payload.get("android"), Mapping) else {}
    aggregates = android.get("onscreen_baseline_aggregates")
    if not isinstance(aggregates, list):
        aggregates = []
    reasons: list[str] = []
    if coverage.get("execution_validity") is not True:
        reasons.append("baseline coverage.execution_validity is not true")
    if not aggregates:
        reasons.append("baseline has no onscreen_baseline_aggregates")
    return {
        "source": source_record(path, path.parent),
        "present": True,
        "qualified": not reasons,
        "failure_reasons": reasons,
        "schema": payload.get("schema"),
        "aggregate_count": len(aggregates),
        "aggregates": aggregates,
        "execution_validity": android.get("execution_validity"),
        "input_response": payload.get("input_response") if isinstance(payload.get("input_response"), Mapping) else None,
        "capture_only": payload.get("capture_only") if isinstance(payload.get("capture_only"), Mapping) else None,
    }


def load_secondary_observers(root: Path) -> dict[str, Any]:
    # These are intentionally not fed into the formal Android aggregate.  The
    # shared loader already preserves their software/capture boundaries.
    return {
        "scope": "Separate secondary input/capture observer session; not formal native-surface presentation proof.",
        "input_response": BASE.load_input_response(root),
        "input_workload_binding": BASE.load_input_workload_binding(root),
        "capture_only": BASE.load_capture_only(root),
    }


def load_host_context(root: Path) -> dict[str, Any] | None:
    """Summarize host contention evidence without treating it as causality."""
    baseline = BASE.load_host_context(root)
    path = root / HOST_LOAD_NAME
    during_soak: dict[str, Any] | None = None
    if path.is_file():
        payload = read_json(path)
        if isinstance(payload, Mapping):
            load_text = payload.get("load") if isinstance(payload.get("load"), str) else ""
            swap_text = payload.get("swap") if isinstance(payload.get("swap"), str) else ""
            load_values: list[float] = []
            load_match = re.search(r"\{\s*([0-9.]+)\s+([0-9.]+)\s+([0-9.]+)\s*\}", load_text)
            if load_match:
                load_values = [float(item) for item in load_match.groups()]
            swap_values: dict[str, float] = {}
            swap_match = re.search(
                r"total\s*=\s*([0-9.]+)M\s+used\s*=\s*([0-9.]+)M\s+free\s*=\s*([0-9.]+)M",
                swap_text,
            )
            if swap_match:
                swap_values = {
                    "total_mib": float(swap_match.group(1)),
                    "used_mib": float(swap_match.group(2)),
                    "free_mib": float(swap_match.group(3)),
                }
            during_soak = {
                "source": source_record(path, root),
                "captured_at_utc": payload.get("at"),
                "load_average_1_5_15": load_values,
                "swap": swap_values,
                "scope": "host-only snapshot during soak while the user's normal desktop apps remained running; not an isolated lab measurement",
            }
    if baseline is None and during_soak is None:
        return None
    return {
        "baseline_context": baseline,
        "during_soak": during_soak,
        "interpretation": "Workloads were run sequentially with the user's active desktop and uncontrolled host load. Timing differences must not be attributed wholly to the Metal surface from this evidence.",
    }


def load_rejected_attempts(root: Path) -> list[dict[str, Any]]:
    """Keep rejected preflight reports visible without treating them as runs."""
    rejected: list[dict[str, Any]] = []
    for name in REJECTED_REPORT_NAMES:
        path = root / name
        if not path.is_file():
            continue
        payload = read_json(path)
        if not isinstance(payload, Mapping):
            continue
        outcome = payload.get("outcome") if isinstance(payload.get("outcome"), Mapping) else {}
        runs = payload.get("runs") if isinstance(payload.get("runs"), list) else []
        errors = payload.get("errors") if isinstance(payload.get("errors"), list) else []
        rejected.append({
            "source": source_record(path, root),
            "schema": payload.get("schema"),
            "status": payload.get("status"),
            "started_at_utc": payload.get("started_at_utc"),
            "finished_at_utc": payload.get("finished_at_utc"),
            "errors": [str(error) for error in errors],
            "run_count": len(runs),
            "measurements_completed": outcome.get("measurements_completed"),
            "classification": "preflight_rejected_before_measurements" if not runs else "rejected_with_partial_runs",
            "scope": "Rejected runner artifact; excluded from formal and soak aggregates.",
        })
    return rejected


def parse_memory_profile(path: Path, root: Path, role: str) -> dict[str, Any] | None:
    """Extract bounded memory facts from sample/vmmap text without raw stacks."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return None
    footprint = re.search(r"^Physical footprint:\s+([^\s]+)", text, re.MULTILINE)
    peak = re.search(r"^Physical footprint \(peak\):\s+([^\s]+)", text, re.MULTILINE)
    entry: dict[str, Any] = {
        "source": source_record(path, root),
        "role": role,
        "physical_footprint": footprint.group(1) if footprint else None,
        "physical_footprint_peak": peak.group(1) if peak else None,
    }
    malloc = re.search(
        r"^DefaultMallocZone_[^\s]+\s+"
        r"(?P<virtual>\S+)\s+(?P<resident>\S+)\s+(?P<dirty>\S+)\s+"
        r"(?P<swapped>\S+)\s+(?P<count>\d+)\s+(?P<allocated>\S+)\s+"
        r"(?P<fragmentation>\S+)\s+(?P<fragmentation_percent>\d+)%\s+(?P<regions>\d+)",
        text,
        re.MULTILINE,
    )
    if malloc:
        entry["default_malloc_zone"] = {
            "virtual": malloc.group("virtual"),
            "resident": malloc.group("resident"),
            "dirty": malloc.group("dirty"),
            "swapped": malloc.group("swapped"),
            "allocation_count": int(malloc.group("count")),
            "allocated": malloc.group("allocated"),
            "fragmentation": malloc.group("fragmentation"),
            "fragmentation_percent": int(malloc.group("fragmentation_percent")),
            "region_count": int(malloc.group("regions")),
        }
    return entry


def load_memory_profiles(root: Path) -> dict[str, Any] | None:
    """Retain separate sample/vmmap memory context, never merge it with RSS."""
    candidates = (
        ("before_player_sample", root.parent / "profile-93368.txt"),
        ("before_qemu_sample", root.parent / "profile-94383.txt"),
        ("after_player_sample", root / "profile-after-player.txt"),
        ("after_qemu_sample", root / "profile-after-qemu.txt"),
        ("after_player_vmmap", root / "vmmap-after-player.txt"),
    )
    entries = [
        parsed
        for role, path in candidates
        if path.is_file()
        for parsed in (parse_memory_profile(path, root, role),)
        if parsed is not None
    ]
    if not entries:
        return None
    return {
        "scope": "Separate sample/vmmap process-memory diagnostics; timestamps are outside the formal observer measurement interval and are not a replacement for observer RSS.",
        "interpretation": "Physical footprint and malloc-zone allocation are retained for memory investigation. They do not establish memory improvement, a Jetsam root cause, or a causal A/B effect from the Metal surface.",
        "entries": entries,
    }


def load_startup_diagnostics(root: Path) -> dict[str, Any] | None:
    """Keep preflight ANR and later clean-boot receipts scoped and explicit."""
    preflight_path = root / "anr-preflight-receipt.json"
    preflight: dict[str, Any] | None = None
    if preflight_path.is_file():
        payload = read_json(preflight_path)
        if isinstance(payload, Mapping):
            preflight = {
                "source": source_record(preflight_path, root),
                "accepted_for_measurements": payload.get("accepted_for_measurements"),
                "reason": payload.get("reason"),
                "epoch": payload.get("epoch"),
            }
    clean_receipts: list[dict[str, Any]] = []
    for name in ("restart-startup.json", "single-invalidation-startup.json"):
        path = root / name
        if not path.is_file():
            continue
        payload = read_json(path)
        if not isinstance(payload, Mapping):
            continue
        events = payload.get("events", payload.get("event_lines", []))
        events_empty = events == "" or events == []
        boot_completed = payload.get("boot_completed") == "1" or payload.get("boot_completed_observed") is True
        accepted = payload.get("accepted_no_startup_anr")
        clean_receipts.append({
            "source": source_record(path, root),
            "boot_completed": boot_completed,
            "event_lines_empty": events_empty,
            "accepted_no_startup_anr": accepted,
            "clean_boot_evidence": boot_completed and events_empty and (accepted is not False),
            "boot_id": payload.get("boot_id"),
        })
    anr_log_path = root / "systemui-anr-events.txt"
    last_anr_path = root / "systemui-lastanr.txt"
    if preflight is None and not clean_receipts and not anr_log_path.is_file() and not last_anr_path.is_file():
        return None
    return {
        "scope": "Startup receipts are separate from the formal Metal observer interval; clean later boots do not prove a universal startup-ANR repair.",
        "preflight": preflight,
        "clean_boot_receipts": clean_receipts,
        "anr_event_log": source_record(anr_log_path, root) if anr_log_path.is_file() else None,
        "last_anr_snapshot": source_record(last_anr_path, root) if last_anr_path.is_file() else None,
    }


def load_post_diagnostic_display_stall(root: Path) -> dict[str, Any] | None:
    """Summarize the post-benchmark stall without folding it into qualification."""
    path = root / POST_DIAGNOSTIC_STALL_NAME
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return {
            "source": source_record(path, root),
            "present": True,
            "valid": False,
            "failure_reasons": ["post-diagnostic display-stall artifact is not an object"],
        }
    metal = payload.get("metal") if isinstance(payload.get("metal"), Mapping) else {}
    observed = payload.get("observed") if isinstance(payload.get("observed"), str) else None
    return {
        "source": source_record(path, root),
        "present": True,
        "valid": True,
        "at": payload.get("at"),
        "phase": payload.get("phase"),
        "measured_observer_already_stopped": payload.get("measured_observer_already_stopped"),
        "observation": observed,
        "processes_alive": "processesalive" in (observed or "").lower() or "processes alive" in (observed or "").lower(),
        "receive_path_sparse": "sparse" in (observed or "").lower(),
        "source_cause_unresolved": "causeunresolved" in (observed or "").lower() or "cause unresolved" in (observed or "").lower(),
        "metal_snapshot": {
            "errors": metal.get("errors"),
            "received": metal.get("received"),
            "presented": metal.get("presented"),
            "dropped_or_coalesced": metal.get("droppedOrCoalesced"),
            "window_fps": metal.get("presentedWindowFPS"),
            "allocation_bytes": metal.get("allocationBytes"),
            "width": metal.get("width"),
            "height": metal.get("height"),
        },
        "external_intervention_count": len(payload.get("external_interventions", [])) if isinstance(payload.get("external_interventions"), list) else 0,
        "invalidation_scope": payload.get("invalidation_scope"),
        "scope": "Post-benchmark diagnostic outside the formal observer interval; it cannot retroactively change primary process/identity coverage or retained raw guest timings. Continuous presented play was a separate status and was not qualified in the primary observer; this artifact cannot establish or invalidate a continuous visible-play claim, and it cannot support full stability.",
    }


def load_presentation_flat_interval_diagnostic(root: Path) -> dict[str, Any] | None:
    """Keep an externally extracted flat-interval list as a non-gating diagnostic."""
    path = root / PRESENTATION_FLAT_INTERVALS_NAME
    if not path.is_file():
        return None
    payload = read_json(path)
    if not isinstance(payload, Mapping):
        return {
            "source": source_record(path, root),
            "present": True,
            "valid": False,
            "failure_reasons": ["presentation flat-interval artifact is not an object"],
            "scope": "External flat-presentation diagnostic; never a qualification gate.",
        }
    intervals_payload = payload.get("intervals") if isinstance(payload.get("intervals"), list) else []
    intervals: list[dict[str, Any]] = []
    for item in intervals_payload:
        if not isinstance(item, Mapping):
            continue
        start = item.get("start")
        end = item.get("end")
        seconds = item.get("seconds")
        if not isinstance(start, str) or not isinstance(end, str) or not finite_number(seconds):
            continue
        intervals.append({
            "start_utc": start,
            "end_utc": end,
            "seconds": float(seconds),
            "presented": item.get("presented"),
            "received_delta": item.get("received_delta"),
            "uploaded_delta": item.get("uploaded_delta"),
        })
    longest = max(intervals, key=lambda item: float(item["seconds"])) if intervals else None
    return {
        "source": source_record(path, root),
        "present": True,
        "valid": True,
        "at": payload.get("at"),
        "scope": payload.get("scope") or "External flat-presentation diagnostic; threshold is source-defined and not a failure gate.",
        "same_session": payload.get("same_session"),
        "interval_count": len(intervals),
        "total_seconds": sum(float(item["seconds"]) for item in intervals),
        "longest_interval": longest,
        "intervals": intervals,
        "gui_raise_observation": payload.get("gui_raise_observation"),
        "qualification_gate": False,
    }


def load_prior_first_metal_candidate(root: Path) -> dict[str, Any] | None:
    """Link the first Metal report as an intermediate snapshot, never baseline A/B."""
    prior_root = root.parent / "native-surface-after"
    if prior_root.resolve() == root.resolve():
        return None
    analysis_path = prior_root / "after-analysis.json"
    report_path = prior_root / "REPORT.md"
    if not analysis_path.is_file() and not report_path.is_file():
        return None
    return {
        "scope": "Intermediate first-Metal candidate retained for comparison context; not the final A2 validation and not reinterpreted as an A2 result.",
        "final": False,
        "analysis": source_record(analysis_path, root) if analysis_path.is_file() else None,
        "report": source_record(report_path, root) if report_path.is_file() else None,
    }


def analyze(root: Path, baseline_path: Path) -> dict[str, Any]:
    root = root.expanduser().resolve()
    baseline_path = baseline_path.expanduser().resolve()
    observer = load_observer(root)
    baseline = load_baseline(baseline_path)
    reports: list[dict[str, Any]] = []
    formal_runs: list[dict[str, Any]] = []
    soak_runs: list[dict[str, Any]] = []
    async_runs: list[dict[str, Any]] = []
    report_failures: list[str] = []
    for name in FORMAL_REPORT_NAMES:
        path = root / name
        if not path.is_file():
            continue
        try:
            report, runs = load_android_report(path, root, "formal", observer)
            reports.append(report)
            formal_runs.extend(runs)
        except AnalysisError as error:
            report_failures.append(str(error))
    for name in SOAK_REPORT_NAMES:
        path = root / name
        if not path.is_file():
            continue
        try:
            report, runs = load_android_report(path, root, "soak", observer)
            reports.append(report)
            soak_runs.extend(runs)
        except AnalysisError as error:
            report_failures.append(str(error))
    for name in ASYNC_DIAGNOSTIC_REPORT_NAMES:
        path = root / name
        if not path.is_file():
            continue
        try:
            report, runs = load_android_report(path, root, "async_90s", observer)
            reports.append(report)
            async_runs.extend(runs)
        except AnalysisError as error:
            report_failures.append(str(error))
    qualified_formal = [run for run in formal_runs if run.get("qualification", {}).get("qualified")]
    qualified_soak = [run for run in soak_runs if run.get("qualification", {}).get("qualified")]
    qualified_async = [run for run in async_runs if run.get("qualification", {}).get("qualified")]
    formal_aggregates = aggregate_runs(qualified_formal, "formal", True)
    soak_aggregates = aggregate_runs(soak_runs, "soak", False)
    async_aggregates = aggregate_runs(qualified_async, "async_90s", True)
    comparisons = compare_aggregates(baseline.get("aggregates", []), formal_aggregates)
    observer_segments = observer_counter_segments(observer, [*formal_runs, *soak_runs, *async_runs])
    failures = [
        {
            "run_id": run.get("run_id"),
            "phase": run.get("phase"),
            "mode": run.get("mode"),
            "iterations": run.get("iterations"),
            "failure_reasons": run.get("qualification", {}).get("failure_reasons", []),
        }
        for run in [*formal_runs, *soak_runs, *async_runs]
        if not run.get("qualification", {}).get("qualified")
    ]
    formal_status = "qualified" if qualified_formal else "no qualified formal runs"
    observer_for_output = dict(observer)
    observer_for_output.pop("_counter_rows", None)
    return {
        "schema": SCHEMA,
        "generated_at_utc": dt.datetime.now(dt.timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z"),
        "evidence_root": str(root),
        "baseline": baseline,
        "observer": observer_for_output,
        "observer_presentation_segments": observer_segments,
        "reports": reports,
        "formal": {
            "status": formal_status,
            "run_count": len(formal_runs),
            "qualified_run_count": len(qualified_formal),
            "aggregates": formal_aggregates,
            "runs": BASE.strip_private_vectors(formal_runs),
        },
        "soak": {
            "status": "qualified-separate" if qualified_soak else ("present-unqualified" if soak_runs else "missing"),
            "run_count": len(soak_runs),
            "qualified_run_count": len(qualified_soak),
            "aggregates": soak_aggregates,
            "runs": BASE.strip_private_vectors(soak_runs),
        },
        "async_90s": {
            "status": "qualified-separate" if qualified_async else ("present-unqualified" if async_runs else "missing"),
            "run_count": len(async_runs),
            "qualified_run_count": len(qualified_async),
            "aggregates": async_aggregates,
            "runs": BASE.strip_private_vectors(async_runs),
        },
        "comparisons": comparisons,
        "failed_runs": failures,
        "report_failures": report_failures,
        "secondary_observers": load_secondary_observers(root),
        "host_context": load_host_context(root),
        "rejected_attempts": load_rejected_attempts(root),
        "memory_profiles": load_memory_profiles(root),
        "startup_diagnostics": load_startup_diagnostics(root),
        "post_diagnostic_display_stall": load_post_diagnostic_display_stall(root),
        "presentation_flat_interval_diagnostic": load_presentation_flat_interval_diagnostic(root),
        "before_pool_host_observer": load_separate_observer(
            root,
            BEFORE_POOL_OBSERVER_NAME,
            "Before-pool host observer for home/display diagnostics; not matched to formal A/B and never used for formal qualification.",
        ),
        "prior_first_metal_candidate": load_prior_first_metal_candidate(root),
        "validation": {
            "formal_qualification": [
                "runner report status complete",
                "outcome.measurements_completed true",
                "outcome.session_constant true",
                "outcome.player_identity_constant true",
                "raw samples JSON present",
                "Metal observer status complete, or owner-stopped after minimum soak, with no failures",
                "observer player and QEMU identities constant",
                "run session epoch and interval match observer coverage",
            ],
            "comparison_scope": "Qualified baseline aggregates versus qualified after formal raw-array aggregates only; soak and secondary observers are separate.",
            "limits": [
                "Observer presented timestamp/counter FPS is diagnostic host evidence and does not prove physical scan-out or game FPS.",
                "uniqueContentPresented is a monotonic transport-frame sequence count at the Metal presentation surface; it is not guest pixel/content uniqueness and is not guest/game FPS.",
                "Presentation timestamps refer to the Metal drawable presentedTime/lastPresentedTime boundary; they are not a physical scan-out or photon measurement.",
                "allocationBytes is reported as requested pixel storage for the configured texture and staging slots; it is not Metal allocatedSize, drawable-pool residency, VRAM, or process physical memory.",
                "The observer retains at most 64 timestamps per metrics observation; timestamp FPS is computed only inside the latest fragment. Overall rate uses counter deltas/time windows, and fragments are never pooled across omitted timestamps.",
                "Zero-delta counter windows are retained and reported as rate 0 over their positive observed elapsed time. Flat/limited presentation progress is a separate gate from process identity and metrics snapshot validity; raw guest timings remain retained, but a flat run is not qualified as continuous presented play.",
                "The observer-reported scalar window FPS is a retained diagnostic and may be stale while the presentation counter is flat. Repetition across zero-delta windows is flagged as stale-scalar evidence without assigning a cause or applying an arbitrary FPS threshold.",
                "External presentation-flat interval lists are diagnostic context only. Their source-defined listing threshold is not used as a failure threshold or formal qualification rule.",
                "A missing or failed observer disqualifies formal after runs from the comparison; guest raw timings remain retained with failure reasons.",
                "The report does not claim Apple Virtualization parity, Play Integrity behavior, or a stability acceptance threshold.",
                "A post-benchmark display-stall artifact was captured after the observer stopped. It is outside qualification and cannot retroactively change primary process/identity coverage or retained raw guest timings; the primary observer's continuous presented-play status was already unqualified, so this artifact cannot establish or invalidate a continuous visible-play claim. It prevents a full stability claim beyond that window.",
                "Observer physical footprint is sampled proc_pid_rusage data summarized as observed p50/p95/max plus first/last growth; it is not a lifetime peak and is separate from RSS and sample/vmmap diagnostics.",
                "The before-pool host observer is a separate home/display diagnostic and is never matched to formal A/B or used for Android qualification.",
                "This validates the player presentation leaf only; it does not establish a native or zero-copy end-to-end path. The Library preview CGImage/SwiftUI path is outside this scope.",
                "Host contention snapshots document an active desktop session and uncontrolled load; they do not support causal attribution of timing differences solely to the Metal surface.",
                "This analyzer performs no benchmark, GUI, ADB, process launch, or runtime mutation.",
            ],
        },
    }


def fmt(value: Any) -> str:
    return "—" if not finite_number(value) else f"{float(value):.3f}"


def fmt_bytes(value: Any) -> str:
    if not finite_number(value) or float(value) < 0:
        return "—"
    numeric = float(value)
    if numeric >= 1024 ** 3:
        return f"{numeric / (1024 ** 3):.3f} GiB ({int(numeric):,} B)"
    if numeric >= 1024 ** 2:
        return f"{numeric / (1024 ** 2):.3f} MiB ({int(numeric):,} B)"
    if numeric >= 1024:
        return f"{numeric / 1024:.3f} KiB ({int(numeric):,} B)"
    return f"{int(numeric):,} B"


def fmt_signed_bytes(value: Any) -> str:
    if not finite_number(value):
        return "—"
    numeric = float(value)
    if numeric < 0:
        return "−" + fmt_bytes(-numeric)
    return fmt_bytes(numeric)


def fmt_range(value: Any) -> str:
    if not isinstance(value, Mapping) or not finite_number(value.get("min")) or not finite_number(value.get("max")):
        return "—"
    return f"{float(value['min']):.3f}–{float(value['max']):.3f}"


def report_markdown(analysis: Mapping[str, Any]) -> str:
    baseline = analysis.get("baseline") if isinstance(analysis.get("baseline"), Mapping) else {}
    observer = analysis.get("observer") if isinstance(analysis.get("observer"), Mapping) else {}
    formal = analysis.get("formal") if isinstance(analysis.get("formal"), Mapping) else {}
    soak = analysis.get("soak") if isinstance(analysis.get("soak"), Mapping) else {}
    lines = [
        "# Native Metal surface validation",
        "",
        f"Generated: `{analysis.get('generated_at_utc')}`",
        f"Evidence root: `{analysis.get('evidence_root')}`",
        f"Baseline: `{baseline.get('source', {}).get('path', '—') if isinstance(baseline.get('source'), Mapping) else '—'}`",
        "",
        "This report qualifies evidence and compares measured populations. It does not declare a performance pass or native parity.",
        "",
        "## Qualification status",
        "",
        f"- Qualified baseline: **{baseline.get('qualified', False)}** ({baseline.get('aggregate_count', 0)} aggregate groups)",
        f"- Metal observer coverage: **{observer.get('successful', False)}** ({observer.get('observation_count', 0)} observations; status `{observer.get('status', '—')}`, scope `{observer.get('status_scope', '—')}`)",
        f"- Formal after: **{formal.get('status', '—')}** ({formal.get('qualified_run_count', 0)} / {formal.get('run_count', 0)} runs qualified)",
        f"- Soak: **{soak.get('status', '—')}** ({soak.get('qualified_run_count', 0)} / {soak.get('run_count', 0)} runs qualified; kept separate)",
        "",
    ]
    prior = analysis.get("prior_first_metal_candidate") if isinstance(analysis.get("prior_first_metal_candidate"), Mapping) else None
    if prior:
        prior_analysis = prior.get("analysis") if isinstance(prior.get("analysis"), Mapping) else {}
        prior_report = prior.get("report") if isinstance(prior.get("report"), Mapping) else {}
        prior_analysis_path = prior_analysis.get("path", "—")
        prior_report_path = prior_report.get("path", "—")
        lines.append(f"Intermediate first-Metal candidate (not final A2): [analysis]({prior_analysis_path}) · [report]({prior_report_path}).")
        lines.append("")
    if not baseline.get("qualified"):
        lines.append(f"Baseline qualification failures: `{'; '.join(baseline.get('failure_reasons', []))}`")
        lines.append("")
    if not observer.get("successful"):
        lines.append("Observer qualification failures:")
        lines.extend(f"- {reason}" for reason in observer.get("failure_reasons", []))
        lines.append("")
    lines.append("## Formal after versus qualified baseline")
    lines.append("")
    lines.append("Chỉ các after runs vượt toàn bộ identity/session/observer gates mới xuất hiện ở bảng này. Các percentile của mỗi group đều đến từ raw arrays của group đó.")
    lines.append("Bảng này giữ raw guest timings theo các gate trên; nó không biến một segment có counter presentation phẳng thành bằng chứng continuous presented play. Trạng thái presentation riêng nằm ở phần Metal observer và per-run segments.")
    lines.append("")
    comparisons = analysis.get("comparisons") if isinstance(analysis.get("comparisons"), list) else []
    if comparisons:
        lines.append("| mode | iterations | finish | baseline runs | after runs | baseline p50/p95/p99 (ms) | after p50/p95/p99 (ms) | Δ p50/p95/p99 (ms) | ratio p50/p95/p99 | baseline p95 range | after p95 range |")
        lines.append("|---|---:|:---:|---:|---:|---|---|---|---|---|---|")
        for row in comparisons:
            before = row.get("baseline_metric", {})
            current = row.get("after_metric", {})
            lines.append(
                f"| {row.get('mode')} | {row.get('iterations')} | {row.get('finish_each_frame')} | {row.get('baseline_run_count')} | {row.get('after_run_count')} | {fmt(before.get('p50'))}/{fmt(before.get('p95'))}/{fmt(before.get('p99'))} | {fmt(current.get('p50'))}/{fmt(current.get('p95'))}/{fmt(current.get('p99'))} | {fmt(row.get('delta_p50_ms'))}/{fmt(row.get('delta_p95_ms'))}/{fmt(row.get('delta_p99_ms'))} | {fmt(row.get('ratio_p50'))}/{fmt(row.get('ratio_p95'))}/{fmt(row.get('ratio_p99'))} | {fmt_range(row.get('baseline_per_run_p95_range_ms'))} | {fmt_range(row.get('after_per_run_p95_range_ms'))} |"
            )
    else:
        lines.append("Chưa có comparison đủ điều kiện. Đây là kết quả qualification failure, không phải số đo bằng không.")
    lines.append("")
    async_diagnostic = analysis.get("async_90s") if isinstance(analysis.get("async_90s"), Mapping) else None
    if async_diagnostic and async_diagnostic.get("run_count", 0):
        lines.append("## Separate 90-second async GPU diagnostic")
        lines.append("")
        lines.append(f"Artifact status: **{async_diagnostic.get('status', '—')}** ({async_diagnostic.get('qualified_run_count', 0)} / {async_diagnostic.get('run_count', 0)} run qualified). This run is retained separately and is not added to the formal comparison or soak population.")
        lines.append("")
        async_groups = async_diagnostic.get("aggregates") if isinstance(async_diagnostic.get("aggregates"), list) else []
        if async_groups:
            lines.append("| mode | iterations | finish | runs | selected metric p50/p95/p99 (ms) | per-run p95 range |")
            lines.append("|---|---:|:---:|---:|---|---|")
            for group in async_groups:
                metric = metric_for_group(group)
                lines.append(f"| {group.get('mode')} | {group.get('iterations')} | {group.get('finish_each_frame')} | {group.get('run_count')} | {fmt(metric.get('p50'))}/{fmt(metric.get('p95'))}/{fmt(metric.get('p99'))} | {fmt_range(group.get('per_run_selected_metric_p95_range_ms'))} |")
        lines.append("")
    lines.append("## Metal observer")
    lines.append("")
    lines.append(f"Process identity constant: **{observer.get('player_identity_constant', False)}** (player), **{observer.get('qemu_identity_constant', False)}** (QEMU). Epoch all match: **{observer.get('epoch_all_match', False)}**. Final gate epoch match: **{observer.get('final_gate_epoch_match', False)}**.")
    lines.append(f"Terminal status: `{observer.get('status', '—')}`; accepted scope `{observer.get('status_scope', '—')}`; owner stop `{observer.get('stopped_by_owner', False)}`; actual duration `{fmt(observer.get('actual_duration_seconds'))}` s; minimum soak met `{observer.get('minimum_soak_seconds_met', False)}`.")
    lines.append(f"Coverage window: `{observer.get('first_observation_utc', '—')}` → `{observer.get('last_observation_utc', '—')}`; observer session epoch `{observer.get('session_epoch', '—')}`.")
    metrics_freshness = observer.get("metrics_freshness") if isinstance(observer.get("metrics_freshness"), Mapping) else {}
    progress = observer.get("presentation_progress") if isinstance(observer.get("presentation_progress"), Mapping) else {}
    flat_intervals = progress.get("flat_intervals") if isinstance(progress.get("flat_intervals"), Mapping) else {}
    scalar_fps = progress.get("reported_scalar_fps") if isinstance(progress.get("reported_scalar_fps"), Mapping) else {}
    freshness_stats = metrics_freshness.get("freshness_seconds") if isinstance(metrics_freshness.get("freshness_seconds"), Mapping) else {}
    generated_age_stats = metrics_freshness.get("generated_age_seconds") if isinstance(metrics_freshness.get("generated_age_seconds"), Mapping) else {}
    lines.append(f"Metrics snapshot metadata: **{metrics_freshness.get('snapshot_metadata_valid', False)}**; snapshots `{metrics_freshness.get('snapshot_count', '—')}`; strictly increasing observer timestamps `{metrics_freshness.get('observed_timestamps_strictly_increasing', False)}`; freshness p50/p95/max `{fmt(freshness_stats.get('p50'))}/{fmt(freshness_stats.get('p95'))}/{fmt(freshness_stats.get('max'))}` s; generated age p50/p95/max `{fmt(generated_age_stats.get('p50'))}/{fmt(generated_age_stats.get('p95'))}/{fmt(generated_age_stats.get('max'))}` s.")
    lines.append(f"Presentation progress status: **{progress.get('status', '—')}**; continuous presented-play qualified **{progress.get('continuous_presented_play_qualified', False)}**; valid windows `{progress.get('valid_window_count', '—')}`, positive `{progress.get('positive_progress_window_count', '—')}`, zero-delta `{progress.get('zero_progress_window_count', '—')}`, invalid/regressed `{progress.get('invalid_window_count', '—')}`; counter rate over valid observed time `{fmt(progress.get('counter_rate_per_observed_second'))}` sequences/s.")
    lines.append(f"Flat counter intervals: `{flat_intervals.get('interval_count', '—')}` contiguous intervals, total `{fmt(flat_intervals.get('total_seconds'))}` s, maximum `{fmt(flat_intervals.get('max_seconds'))}` s; repeated scalar during zero-progress windows `{scalar_fps.get('unchanged_during_zero_progress_window_count', '—')}`, stale-scalar flag **{scalar_fps.get('stale_scalar_fps_suspected', False)}**. These flags separate presentation progress from process/metadata health and do not identify a cause.")
    counter = observer.get("counter_delta_time_windows") if isinstance(observer.get("counter_delta_time_windows"), Mapping) else {}
    timestamps = observer.get("recent_timestamp_window") if isinstance(observer.get("recent_timestamp_window"), Mapping) else {}
    lines.append("")
    lines.append("### Last-600 moving FPS diagnostic")
    lines.append("")
    lines.append("Counter FPS dùng delta giữa hai observer samples và elapsed time làm rate tổng thể; timestamp FPS chỉ tính trong fragment cuối của một observation. Observer giữ tối đa 64 timestamp mỗi metrics snapshot, nên không được gộp các fragment qua phần timestamp bị bỏ. Timestamp là boundary `Metal drawable presentedTime`/`lastPresentedTime`, không phải guest/game FPS hay photon scan-out. Không dùng percentile toàn bộ observer.")
    lines.append("")
    lines.append("| counter windows used | weighted FPS | latest window FPS | min window FPS | max window FPS | invalid windows | latest fragment timestamps | latest-fragment FPS |")
    lines.append("|---:|---:|---:|---:|---:|---:|---:|---:|")
    lines.append(f"| {counter.get('last_600_window_count', '—')} | {fmt(counter.get('weighted_fps_last_600'))} | {fmt(counter.get('latest_window_fps'))} | {fmt(counter.get('min_window_fps'))} | {fmt(counter.get('max_window_fps'))} | {counter.get('invalid_window_count', '—')} | {timestamps.get('last_fragment_timestamp_count', '—')} | {fmt(timestamps.get('latest_fragment_fps', timestamps.get('fps'))) } |")
    lines.append(f"Timestamp fragments observed: `{timestamps.get('fragment_count', '—')}`, max points in a fragment `{timestamps.get('fragment_timestamp_count_max', '—')}`, observer cap `{timestamps.get('sampling_limit_per_observation', '—')}`. Fragment FPS values retained: `{timestamps.get('fragment_fps_count', '—')}`; they are not pooled.")
    reported = observer.get("reported_window_fps") if isinstance(observer.get("reported_window_fps"), Mapping) else {}
    lines.append("")
    lines.append(f"Latest retained scalar window FPS (observer-reported, separate diagnostic): presented transport frames **{fmt(reported.get('presented'))}**, transport-frame sequences **{fmt(reported.get('unique_content_presented'))}**. This scalar may remain stale while the current counter is flat; the adjacent counter windows above are the current progression evidence.")
    storage = observer.get("requested_pixel_storage") if isinstance(observer.get("requested_pixel_storage"), Mapping) else {}
    if storage:
        lines.append(f"Requested pixel storage snapshot: texture slots `{storage.get('texture_slots', '—')}`, texture bytes `{storage.get('texture_bytes', '—')}`, staging bytes `{storage.get('staging_bytes', '—')}`, allocation bytes `{storage.get('allocation_bytes', '—')}`. Đây là requested storage của các slot texture/staging, không phải VRAM/RAM thực tế.")
    lines.append("")
    rss = observer.get("player_rss_kib") if isinstance(observer.get("player_rss_kib"), Mapping) else {}
    lines.append(f"Player RSS observer summary: p50 **{fmt(rss.get('p50'))} KiB**, p95 **{fmt(rss.get('p95'))} KiB**, max **{fmt(rss.get('max'))} KiB** ({rss.get('count', 0)} samples). Đây là RSS của process player; không phải physical footprint, VRAM hay toàn bộ app memory.")
    player_physical = observer.get("player_physical_footprint") if isinstance(observer.get("player_physical_footprint"), Mapping) else {}
    qemu_physical = observer.get("qemu_physical_footprint") if isinstance(observer.get("qemu_physical_footprint"), Mapping) else {}
    if player_physical or qemu_physical:
        lines.append("")
        lines.append("### Observed physical footprint")
        lines.append("")
        lines.append("Đây là physical footprint được lấy ở từng observer sample qua libproc. p50/p95/max chỉ là thống kê các giá trị đã quan sát, không phải lifetime peak và không thay thế sample/vmmap diagnostics.")
        lines.append("")
        lines.append("| process | observed p50 | observed p95 | observed max | first → last | growth | elapsed | source |")
        lines.append("|---|---:|---:|---:|---|---:|---:|---|")
        for process, summary in (("player", player_physical), ("QEMU", qemu_physical)):
            stats = summary.get("observed_statistics") if isinstance(summary.get("observed_statistics"), Mapping) else {}
            first_last = f"{fmt_bytes(summary.get('first_observed_bytes'))} → {fmt_bytes(summary.get('last_observed_bytes'))}"
            source = summary.get("source")
            if isinstance(source, list):
                source = ", ".join(str(item) for item in source)
            lines.append(f"| {process} | {fmt_bytes(stats.get('p50'))} | {fmt_bytes(stats.get('p95'))} | {fmt_bytes(stats.get('max'))} | {first_last} | {fmt_signed_bytes(summary.get('growth_bytes'))} | {fmt(summary.get('elapsed_seconds'))} s | {source or '—'} |")
    lines.append("")
    segments = analysis.get("observer_presentation_segments") if isinstance(analysis.get("observer_presentation_segments"), list) else []
    lines.append("### Per-run presentation counter segments")
    lines.append("")
    lines.append("Mỗi dòng chỉ dùng observer samples nằm trong interval của chính run đó, sau khi loại warmup. Counter delta là transport-frame sequence/presented counter tại Metal presentation surface; rate này không phải guest/game FPS. Timestamp fragment rate chỉ tính trong fragment cuối của từng observation. Raw guest-run qualification và continuous presented-play qualification là hai trạng thái riêng: counter phẳng vẫn giữ raw timings, nhưng không được gọi là continuous presented play.")
    lines.append("")
    if segments:
        lines.append("| phase | run | status | observer samples | counter source | counter Δ | observed s | counter rate/s | progress status | zero windows | max flat s | continuous presented play | last fragment points | fragment rate/s | player RSS p50/p95/max KiB |")
        lines.append("|---|---|---|---:|---|---:|---:|---:|---|---:|---:|:---:|---:|---:|---|")
        for segment in segments:
            counter_segment = segment.get("presentation_counter") if isinstance(segment.get("presentation_counter"), Mapping) else {}
            progress_segment = segment.get("presentation_progress") if isinstance(segment.get("presentation_progress"), Mapping) else {}
            flat_segment = progress_segment.get("flat_intervals") if isinstance(progress_segment.get("flat_intervals"), Mapping) else {}
            timestamp_segment = segment.get("timestamp_fragments") if isinstance(segment.get("timestamp_fragments"), Mapping) else {}
            rss_segment = segment.get("player_rss_kib") if isinstance(segment.get("player_rss_kib"), Mapping) else {}
            lines.append(
                f"| {segment.get('phase', '—')} | {segment.get('run_id', '—')} | {segment.get('status', '—')} | {segment.get('observer_sample_count', '—')} | {counter_segment.get('source', '—')} | {fmt(counter_segment.get('delta'))} | {fmt(segment.get('observed_span_seconds'))} | {fmt(counter_segment.get('rate_per_observed_second'))} | {progress_segment.get('status', '—')} | {progress_segment.get('zero_progress_window_count', '—')} | {fmt(flat_segment.get('max_seconds'))} | {segment.get('continuous_presented_play_qualified', False)} | {timestamp_segment.get('latest_fragment_point_count', '—')} | {fmt(timestamp_segment.get('latest_fragment_rate_per_second'))} | {fmt(rss_segment.get('p50'))}/{fmt(rss_segment.get('p95'))}/{fmt(rss_segment.get('max'))} |"
            )
    else:
        lines.append("Chưa có observer segment nào để gán vào interval của run.")
    lines.append("")
    external_flat = analysis.get("presentation_flat_interval_diagnostic") if isinstance(analysis.get("presentation_flat_interval_diagnostic"), Mapping) else None
    if external_flat:
        lines.append("## External flat-presentation interval diagnostic")
        lines.append("")
        lines.append(f"Source: `{external_flat.get('source', {}).get('path', '—') if isinstance(external_flat.get('source'), Mapping) else '—'}`; valid `{external_flat.get('valid', False)}`; intervals `{external_flat.get('interval_count', '—')}`; total `{fmt(external_flat.get('total_seconds'))}` s. This is a separately extracted diagnostic list; its source-defined interval threshold is not a failure threshold and does not alter process, metrics, raw guest-run, or formal qualification.")
        longest_external = external_flat.get("longest_interval") if isinstance(external_flat.get("longest_interval"), Mapping) else None
        if longest_external:
            lines.append(f"Longest listed interval: `{longest_external.get('start_utc', '—')}` → `{longest_external.get('end_utc', '—')}` ({fmt(longest_external.get('seconds'))} s); presented counter `{longest_external.get('presented', '—')}`, received Δ `{longest_external.get('received_delta', '—')}`, uploaded Δ `{longest_external.get('uploaded_delta', '—')}`.")
        if external_flat.get("gui_raise_observation"):
            lines.append(f"Observation context: {external_flat.get('gui_raise_observation')}")
        lines.append("")
    before_pool = analysis.get("before_pool_host_observer") if isinstance(analysis.get("before_pool_host_observer"), Mapping) else None
    if before_pool:
        lines.append("## Before-pool host observer (separate home diagnostic)")
        lines.append("")
        lines.append(f"Status: `{before_pool.get('status', '—')}`; observations `{before_pool.get('observation_count', '—')}`; actual duration `{fmt(before_pool.get('actual_duration_seconds'))}` s. This artifact is scoped as `{before_pool.get('scope', '—')}`.")
        lines.append("It is retained for the before-pool home/display diagnostic and is not matched to the formal A/B session, not used to qualify Android runs, and not pooled with the main observer.")
        lines.append("")
        separate_player = before_pool.get("player_physical_footprint") if isinstance(before_pool.get("player_physical_footprint"), Mapping) else {}
        separate_qemu = before_pool.get("qemu_physical_footprint") if isinstance(before_pool.get("qemu_physical_footprint"), Mapping) else {}
        for process, summary in (("player", separate_player), ("QEMU", separate_qemu)):
            stats = summary.get("observed_statistics") if isinstance(summary.get("observed_statistics"), Mapping) else {}
            lines.append(f"- {process} observed physical footprint p50/p95/max: `{fmt_bytes(stats.get('p50'))}` / `{fmt_bytes(stats.get('p95'))}` / `{fmt_bytes(stats.get('max'))}`; first → last `{fmt_bytes(summary.get('first_observed_bytes'))}` → `{fmt_bytes(summary.get('last_observed_bytes'))}`; growth `{fmt_signed_bytes(summary.get('growth_bytes'))}` over `{fmt(summary.get('elapsed_seconds'))}` s; source `{summary.get('source', '—')}`.")
        lines.append("")
    host_context = analysis.get("host_context") if isinstance(analysis.get("host_context"), Mapping) else None
    if host_context:
        lines.append("## Host contention context")
        lines.append("")
        during_soak = host_context.get("during_soak") if isinstance(host_context.get("during_soak"), Mapping) else None
        if during_soak:
            load_values = during_soak.get("load_average_1_5_15")
            swap = during_soak.get("swap") if isinstance(during_soak.get("swap"), Mapping) else {}
            lines.append(f"Snapshot during soak: `{during_soak.get('captured_at_utc', '—')}`; load average 1/5/15 `{load_values if load_values else '—'}`; swap used/free `{swap.get('used_mib', '—')}/{swap.get('free_mib', '—')} MiB`.")
        baseline_context = host_context.get("baseline_context")
        if baseline_context:
            lines.append("Earlier host-memory/resource context is retained separately in the source evidence.")
        lines.append(f"{host_context.get('interpretation', 'Host context is observational only.')}")
        lines.append("")
    memory_profiles = analysis.get("memory_profiles") if isinstance(analysis.get("memory_profiles"), Mapping) else None
    if memory_profiles:
        lines.append("## Separate process-memory diagnostics")
        lines.append("")
        lines.append("Các mẫu `/usr/bin/sample` và `vmmap` này được thu riêng khỏi khoảng đo observer. RSS của player ở trên không thể đại diện cho physical footprint hoặc toàn bộ allocation của process.")
        lines.append("")
        lines.append("| scope | physical footprint | peak | DefaultMallocZone |")
        lines.append("|---|---:|---:|---|")
        for entry in memory_profiles.get("entries", []):
            malloc = entry.get("default_malloc_zone") if isinstance(entry.get("default_malloc_zone"), Mapping) else {}
            if malloc:
                malloc_text = f"{malloc.get('allocation_count', '—')} allocations; allocated {malloc.get('allocated', '—')}; swapped {malloc.get('swapped', '—')}"
            else:
                malloc_text = "—"
            lines.append(f"| {entry.get('role', '—')} | {entry.get('physical_footprint', '—')} | {entry.get('physical_footprint_peak', '—')} | {malloc_text} |")
        lines.append("")
        lines.append(memory_profiles.get("interpretation", "Memory diagnostics are observational only."))
        lines.append("")
    startup = analysis.get("startup_diagnostics") if isinstance(analysis.get("startup_diagnostics"), Mapping) else None
    if startup:
        lines.append("## Startup and incident context")
        lines.append("")
        preflight = startup.get("preflight") if isinstance(startup.get("preflight"), Mapping) else None
        if preflight:
            lines.append(f"Preflight SystemUI startup gate: accepted for measurements **{preflight.get('accepted_for_measurements', '—')}**; receipt context says `{preflight.get('reason', '—')}`. The receipt is context, not causality: duplicate drawable submission co-occurred and was fixed, but there is no evidence here that it caused the SystemUI ANR. The preflight ANR remains unresolved for this report.")
        clean_receipts = startup.get("clean_boot_receipts") if isinstance(startup.get("clean_boot_receipts"), list) else []
        clean_count = sum(1 for receipt in clean_receipts if receipt.get("clean_boot_evidence") is True)
        lines.append(f"Later startup receipts with boot completed and no recorded startup event lines: **{clean_count} / {len(clean_receipts)}**. These clean boots are retained as evidence for those boots and do not prove a universal startup-ANR repair.")
        baseline_execution = baseline.get("execution_validity") if isinstance(baseline.get("execution_validity"), Mapping) else {}
        baseline_player = baseline_execution.get("player") if isinstance(baseline_execution.get("player"), Mapping) else {}
        if baseline_player.get("termination_reason"):
            lines.append(f"The earlier baseline player context records `{baseline_player.get('termination_reason')}`. The report does not infer that this was caused by the Metal surface or claim that the issue is fully fixed.")
        lines.append("")
    post_stall = analysis.get("post_diagnostic_display_stall") if isinstance(analysis.get("post_diagnostic_display_stall"), Mapping) else None
    if post_stall:
        lines.append("## Post-benchmark display diagnostic")
        lines.append("")
        lines.append(f"This artifact was captured at `{post_stall.get('at', '—')}` after the formal observer had already stopped (`measured_observer_already_stopped = {post_stall.get('measured_observer_already_stopped', '—')}`). It is outside the qualification window.")
        lines.append(f"Observed context: `{post_stall.get('observation', '—')}`. Processes alive: **{post_stall.get('processes_alive', False)}**; sparse receive path: **{post_stall.get('receive_path_sparse', False)}**; source cause unresolved: **{post_stall.get('source_cause_unresolved', False)}**.")
        metal_snapshot = post_stall.get("metal_snapshot") if isinstance(post_stall.get("metal_snapshot"), Mapping) else {}
        lines.append(f"Post-window Metal snapshot: errors `{metal_snapshot.get('errors', '—')}`, received `{metal_snapshot.get('received', '—')}`, presented `{metal_snapshot.get('presented', '—')}`, dropped/coalesced `{metal_snapshot.get('dropped_or_coalesced', '—')}`, reported window FPS `{fmt(metal_snapshot.get('window_fps'))}`. It does not retroactively change primary process/identity coverage or retained raw guest timings. The primary observer's continuous presented-play status was already unqualified, so this artifact cannot establish or invalidate a continuous visible-play claim; it prevents a full stability claim beyond that window.")
        lines.append("")
    lines.append("## Soak evidence (separate population)")
    lines.append("")
    lines.append("Soak raw arrays remain available for sustained-load diagnostics. They are not pooled into the formal after comparison and do not turn this report into a stability acceptance claim.")
    lines.append("")
    soak_groups = soak.get("aggregates") if isinstance(soak.get("aggregates"), list) else []
    if soak_groups:
        lines.append("| mode | iterations | finish | runs | selected metric p50/p95/p99 (ms) | per-run p95 range |")
        lines.append("|---|---:|:---:|---:|---|---|")
        for group in soak_groups:
            metric = metric_for_group(group)
            lines.append(f"| {group.get('mode')} | {group.get('iterations')} | {group.get('finish_each_frame')} | {group.get('run_count')} | {fmt(metric.get('p50'))}/{fmt(metric.get('p95'))}/{fmt(metric.get('p99'))} | {fmt_range(group.get('per_run_selected_metric_p95_range_ms'))} |")
    else:
        lines.append("Chưa có soak report.")
    lines.append("")
    rejected_attempts = analysis.get("rejected_attempts") if isinstance(analysis.get("rejected_attempts"), list) else []
    if rejected_attempts:
        lines.append("## Rejected preflight artifacts")
        lines.append("")
        lines.append("Các report bị từ chối trước khi đo được giữ riêng để không nhầm thành runtime crash hoặc soak run thất bại.")
        lines.append("")
        for attempt in rejected_attempts:
            errors = "; ".join(attempt.get("errors", [])) or "—"
            lines.append(f"- `{attempt.get('source', {}).get('path', '—') if isinstance(attempt.get('source'), Mapping) else '—'}`: status `{attempt.get('status', '—')}`, classification `{attempt.get('classification', '—')}`, runs `{attempt.get('run_count', '—')}`, error: {errors}.")
        lines.append("")
    secondary = analysis.get("secondary_observers") if isinstance(analysis.get("secondary_observers"), Mapping) else {}
    if any(secondary.get(key) is not None for key in ("input_response", "input_workload_binding", "capture_only")):
        lines.append("## Secondary input/capture observers")
        lines.append("")
        lines.append("Các file input/capture sau surface change được giữ riêng. Chúng không phải host Metal presented-FPS proof và không được gộp vào formal Android aggregates.")
        lines.append("")
        input_response = secondary.get("input_response") if isinstance(secondary.get("input_response"), Mapping) else None
        if input_response:
            metric = input_response.get("software_input_to_capture_ms", {})
            baseline_input = baseline.get("input_response") if isinstance(baseline.get("input_response"), Mapping) else None
            baseline_metric = baseline_input.get("software_input_to_capture_ms", {}) if isinstance(baseline_input, Mapping) else {}
            lines.append("### Software input → captured feedback")
            lines.append("")
            lines.append("The boundary is the end of the flushed DOWN/UP stdin pair to the first copied and decoded feedback marker. It excludes physical input, Mac scan-out, and photon latency.")
            lines.append("")
            lines.append("| population | samples | p50 (ms) | p95 (ms) | p99 (ms) | max (ms) |")
            lines.append("|---|---:|---:|---:|---:|---:|")
            if baseline_input:
                lines.append(f"| qualified baseline | {baseline_input.get('received_samples', '—')} | {fmt(baseline_metric.get('p50'))} | {fmt(baseline_metric.get('p95'))} | {fmt(baseline_metric.get('p99'))} | {fmt(baseline_metric.get('max'))} |")
            lines.append(f"| after | {input_response.get('received_samples', '—')} | {fmt(metric.get('p50'))} | {fmt(metric.get('p95'))} | {fmt(metric.get('p99'))} | {fmt(metric.get('max'))} |")
            if baseline_input:
                lines.append("")
                lines.append("After p50 is lower in this session, while p95/p99 are higher than the baseline session; this is not a uniform improvement claim.")
        capture = secondary.get("capture_only") if isinstance(secondary.get("capture_only"), Mapping) else None
        if capture:
            lines.append(f"- Capture-only observer: raw FPS `{fmt(capture.get('raw_capture_fps'))}`, unique marker FPS `{fmt(capture.get('unique_marker_observation_fps'))}`.")
        binding = secondary.get("input_workload_binding") if isinstance(secondary.get("input_workload_binding"), Mapping) else None
        if binding:
            lines.append(f"- Binding: `{binding.get('guest_touch_down_events', '—')}` guest touches / `{binding.get('host_feedback_samples', '—')}` feedback samples, ordered toggle match `{binding.get('all_toggles_match_in_order', '—')}`.")
        lines.append("")
    failures = analysis.get("failed_runs") if isinstance(analysis.get("failed_runs"), list) else []
    if failures:
        lines.append("## Failure classification")
        lines.append("")
        lines.append("Raw runs remain listed with their reason; they are excluded from the qualified formal comparison.")
        lines.append("")
        for failure in failures:
            lines.append(f"- `{failure.get('run_id', '—')}` ({failure.get('phase', '—')} {failure.get('mode', '—')} i{failure.get('iterations', '—')}): {'; '.join(failure.get('failure_reasons', []))}")
        lines.append("")
    lines.append("## Static audit and limits")
    lines.append("")
    for item in (analysis.get("validation", {}).get("limits", []) if isinstance(analysis.get("validation"), Mapping) else []):
        lines.append(f"- {item}")
    lines.append("")
    lines.append("Formal comparison scope: qualified baseline `onscreen_baseline_aggregates` versus qualified after formal raw arrays. Observer metrics, soak arrays, input response and capture-only files remain separate evidence populations.")
    lines.append("")
    return "\n".join(lines)


def self_test() -> None:
    assert fps_from_times([1.0, 1.0166666667, 1.0333333334]) > 59.0
    coverage = observer_coverage({
        "status": "complete", "failures": [], "session": {"epoch": "epoch"},
        "observations": [
            {"observed_at_utc": "2026-01-01T00:00:00Z", "session_epoch": "epoch",
             "player": {"pid": 1, "start_time": "a", "executable_path": "/player"},
             "qemu": {"pid": 2, "start_time": "b", "executable_path": "/qemu"},
             "metrics": {"presented": 10, "unique_content_presented": 10, "recent_unique_content_times": [1.0, 1.0166666667]}},
            {"observed_at_utc": "2026-01-01T00:00:02Z", "session_epoch": "epoch",
             "player": {"pid": 1, "start_time": "a", "executable_path": "/player"},
             "qemu": {"pid": 2, "start_time": "b", "executable_path": "/qemu"},
             "metrics": {"presented": 130, "unique_content_presented": 130, "recent_unique_content_times": [1.0, 1.0166666667, 1.0333333334]}},
        ],
        "final_gate": {"session_epoch": "epoch",
                        "player": {"pid": 1, "start_time": "a", "executable_path": "/player"},
                        "qemu": {"pid": 2, "start_time": "b", "executable_path": "/qemu"}},
    }, Path("observer.json"), Path("."))
    assert coverage["successful"] is True
    summary = observer_metric_summary(coverage)
    assert summary["counter_delta_time_windows"]["last_600_window_count"] == 1
    assert summary["recent_timestamp_window"]["fps"] > 59.0
    print("analyze-metal-surface-validation.py self-test: PASS")


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=DEFAULT_ROOT)
    parser.add_argument("--baseline", type=Path, default=DEFAULT_BASELINE)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args(argv)
    if args.self_test:
        self_test()
        return 0
    try:
        root = args.root.expanduser().resolve()
        baseline = args.baseline.expanduser().resolve()
        analysis = analyze(root, baseline)
        output = args.output.expanduser().resolve() if args.output else root / "after-analysis.json"
        report = args.report.expanduser().resolve() if args.report else root / "REPORT.md"
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(json.dumps(analysis, indent=2, ensure_ascii=False, sort_keys=True) + "\n", encoding="utf-8")
        report.write_text(report_markdown(analysis), encoding="utf-8")
        print(json.dumps({
            "status": "complete", "analysis": str(output), "report": str(report),
            "baseline_qualified": analysis["baseline"].get("qualified"),
            "observer_successful": analysis["observer"].get("successful"),
            "formal_qualified_runs": analysis["formal"].get("qualified_run_count"),
            "soak_runs": analysis["soak"].get("run_count"),
        }, indent=2, ensure_ascii=False))
        return 0
    except AnalysisError as error:
        print(f"analyze-metal-surface-validation: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
