#!/usr/bin/env python3
"""Focused static contract checks for the dependency-free DisplayWatcher."""

from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / "src/dev/meomeoplayer/displaywatcher/Main.java"
README = ROOT / "README.md"
BUILD = ROOT / "build.sh"


def test_source_has_versioned_state_events_and_main_display_contract() -> None:
    source = SOURCE.read_text(encoding="utf-8")
    assert 'meomeoplayer.guest-display-orientation.v1' in source
    assert '"initial"' in source
    assert '"changed"' in source
    assert '"unavailable"' in source
    assert 'Display.DEFAULT_DISPLAY' in source
    assert 'getRotation()' in source
    assert 'getRealSize(realSize)' in source
    assert 'SystemClock.uptimeMillis()' in source
    assert 'heartbeat' in source


def test_source_avoids_polling_and_new_network_or_root_surface() -> None:
    source = SOURCE.read_text(encoding="utf-8").lower()
    forbidden = (
        "java.net",
        "serversocket",
        "dumpsys",
        "sensormanager",
        "process.root_uid",
    )
    for token in forbidden:
        assert token not in source


def test_documented_lifecycle_and_build_contract() -> None:
    readme = README.read_text(encoding="utf-8")
    build = BUILD.read_text(encoding="utf-8")
    assert "stdin EOF" in readme
    assert "broken stdout" in readme
    assert "logical_width" in readme
    assert "app_process / dev.meomeoplayer.displaywatcher.Main" in readme
    assert "Refusing to write a build artifact inside the repository" in build
    assert "--min-api 31" in build
