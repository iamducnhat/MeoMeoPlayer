#!/usr/bin/env python3
"""Session-fenced native Android SystemUI surface QA.

This harness is intentionally destructive only inside one owner-selected,
disposable managed guest. It installs a probe only when the package is absent,
uses a private ADB endpoint, fences every command against the same runtime
session and guest boot, and restores every changed system value before exit.
The captured surfaces are the guest's real SystemUI; this script never draws a
replacement UI.

Preflight is host-only. The owner must review its receipt and invoke run
against the same live session. A live run has not been performed by the
offline tests.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import os
import re
import shlex
import subprocess
import sys
import time
import urllib.parse
import uuid
import xml.etree.ElementTree as ET
import zlib
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping, Sequence


PACKAGE = "dev.meomeoplayer.systemuiprobe"
ACTIVITY = f"{PACKAGE}/.MainActivity"
REMOTE_ROOT = "/data/local/tmp/meomeo-systemui-surface-qa"
PRIVATE_ADB_PORT_MIN = 5038
MAX_COMMAND_OUTPUT_BYTES = 16 * 1024 * 1024
# UiAutomator can return success while its hierarchy file is still empty or
# contains a transient non-XML diagnostic during a Home/app transition. Keep
# the retry local and bounded so a persistent malformed dump remains a real
# QA failure and a session/fence error still propagates immediately.
UI_DUMP_ATTEMPTS = 2
UI_DUMP_RETRY_DELAY_SECONDS = 0.25
MAX_UI_DUMP_DIAGNOSTIC_BYTES = 8 * 1024
ANDROID_BASELINE_DPI = 160
MIN_PERMISSION_ACTION_DP = 48
# Large text at the 200% accessibility scale makes a full-viewport gesture
# skip over a button-sized interval. Use a smaller bounded page step and
# enough attempts to cover the probe form without an unbounded input loop.
MAX_PROBE_SCROLL_ATTEMPTS = 8
# Android's native grant dialog can place its action row below the first
# high-density viewport.  Three half-page gestures cover the observed
# 640dpi/font2 dialog while keeping a malformed or foreign hierarchy bounded.
MAX_PERMISSION_SCROLL_ATTEMPTS = 3
EDGE_NAVIGATION_DURATION_MS = 300
EDGE_NAVIGATION_DIRECTIONS = ("bottom", "left", "right")
EDGE_NAVIGATION_MODE_EXTRA = "meomeo_mode"
EDGE_NAVIGATION_MODE_VALUE = "physical_navigation"
EDGE_SURFACE_DESCRIPTION = "Physical navigation edge test surface"
EDGE_MARKER_DESCRIPTION = "Physical navigation edge marker"
FAILURE_DIAGNOSTIC_TIMEOUT = 5.0
UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
BOOT_ID_RE = UUID_RE
WINDOW_FOCUS_RE = re.compile(r"mCurrentFocus=Window\{(?P<body>[^}]+)\}")
INTERACTIVE_RE = re.compile(r"\bmInteractive=(true|false)\b")
KEYGUARD_SHOWING_RE = re.compile(
    r"\b(?:mKeyguardShowing|KeyguardShowing|isKeyguardShowing)\s*[:=]\s*(true|false)\b",
    flags=re.IGNORECASE,
)
LONG_PRESS_POWER_BEHAVIOR_RE = re.compile(
    r"\bmLongPressOnPowerBehavior\s*=\s*([A-Z0-9_]+)\b",
)
NULL_VALUES = {"", "null", "none", "NULL"}
PERMISSION_ACTIONS = {"allow", "don't allow", "don’t allow", "deny"}
SYSTEM_UI_PACKAGES = {"com.android.systemui", "com.android.keyguard"}
LAUNCHER_PACKAGES = {
    "com.android.launcher3",
    "com.google.android.apps.nexuslauncher",
    "dev.meomeoplayer.home",
}
# VolumeDialog is a non-focusable TYPE_VOLUME_OVERLAY.  Its underlying
# focused window is still useful as a session/foreground fence, but it must
# be a known guest surface rather than SystemUI itself.
VOLUME_FOCUS_PACKAGES = frozenset(
    set(LAUNCHER_PACKAGES) | {PACKAGE, "com.android.settings"}
)
VOLUME_OVERLAY_TYPE = 2020
VOLUME_OVERLAY_TYPE_NAME = "VOLUME_OVERLAY"
PERMISSION_PACKAGES = {
    "com.google.android.permissioncontroller",
    "com.android.permissioncontroller",
}
NOTIFICATION_IDS = frozenset({"4101", "4102"})
NOTIFICATION_CHANNEL = "systemui_probe"
MEDIA_SESSION_TAG = "MeoMeoSystemUIProbe"
PROBE_LABEL = "MeoMeo SystemUI Probe"
PROBE_CONTROL_LABELS = (
    "Request camera permission", "Request camera access",
    "Post a real Android notification", "Post a notification",
    "Start a real Android media notification", "Start media notification",
    "Apply external-files wallpaper",
)
NOTIFICATION_STACK_RESOURCE_ID = "notification_stack_scroller"
NOTIFICATION_ROW_RESOURCE_ID = "expandableNotificationRow"
MEDIA_CAROUSEL_SCROLLER_RESOURCE_ID = "media_carousel_scroller"
MEDIA_CAROUSEL_RESOURCE_ID = "media_carousel"
MEDIA_CONTROLS_RESOURCE_ID = "qs_media_controls"
MEDIA_HEADER_TITLE_RESOURCE_ID = "header_title"
MEDIA_TITLE = "SystemUI media test"
MEDIA_CONTENT_DESCRIPTION = (
    "SystemUI media test by MeoMeoPlayer is playing from MeoMeo SystemUI Probe"
)
PERMISSION_SCROLL_CLASSES = frozenset({
    "android.widget.scrollview", "android.widget.nestedscrollview",
})
PERMISSION_ROOT_RESOURCE_IDS = frozenset({"grant_singleton", "grant_dialog"})
RECENTS_PACKAGE = "com.android.launcher3"
RECENTS_ACTIVITY = "com.android.quickstep.RecentsActivity"
RECENTS_OVERVIEW_RESOURCE_ID = "overview_panel"
RECENTS_TASK_RESOURCE_ID = "task_view_single"
RECENTS_SCREENSHOT_RESOURCE_ID = "action_screenshot"
POWER_GLOBAL_ACTIONS_ROOT_RESOURCE_ID = "com.android.systemui:id/global_actions_view"
POWER_GLOBAL_ACTIONS_LABEL_RESOURCE_ID = "android:id/message"
POWER_GLOBAL_ACTIONS_WINDOW_NAME = "GlobalActionsDialogLite"
POWER_GLOBAL_ACTION_LABELS = ("Power off", "Restart", "Emergency", "Lockdown")
MUTATION_LABELS = {
    "install-probe", "wm-density-profile", "font-scale-profile", "night-mode-restore",
    "font-scale-restore", "density-restore", "locale-restore", "interactive-restore",
    "start-probe", "start-probe-edge", "force-stop-probe", "uninstall-probe", "expand-notifications",
    "key-home", "key-back", "key-volume", "key-app-switch", "key-power",
    "key-power-menu", "mkdir-remote", "rm-remote",
}
KEYEVENT_LABELS = {
    "KEYCODE_HOME": "key-home", "KEYCODE_BACK": "key-back",
    "KEYCODE_VOLUME_UP": "key-volume", "KEYCODE_VOLUME_DOWN": "key-volume",
    "KEYCODE_APP_SWITCH": "key-app-switch", "KEYCODE_POWER": "key-power",
}


class QAError(RuntimeError):
    """A bounded QA error recorded in the run receipt."""


class FenceError(QAError):
    """The selected process/session/guest is no longer owned by this run."""


class SurfaceError(QAError):
    """A real native surface did not expose the required semantic state."""


class RecentsSurfaceError(SurfaceError):
    """Recents did not reach a complete native observation bracket.

    The bounded poll observations are retained on the exception so a failed
    physical-navigation check can distinguish a malformed XML sample from a
    real Home/Recents transition without treating either as a pass.
    """

    def __init__(self, message: str, observations: Sequence[Mapping[str, Any]]) -> None:
        super().__init__(message)
        self.poll_observations = [dict(observation) for observation in observations]


class ADBTimeout(QAError):
    """An ADB command exceeded its bounded dispatch deadline."""


@dataclasses.dataclass(frozen=True)
class SessionBinding:
    session_path: Path
    qa_root: Path
    adb_path: Path
    sdk_root: Path
    adb_server_port: int
    adb_serial: str
    device_id: str
    session_id: str
    epoch: str
    process_id: int
    avd_name: str
    grpc_port: int
    process_executable_path: Path
    process_start_signature: str
    discovery_path: Path
    avd_directory: Path | None = None
    process_uid: int | None = None

    def identity(self) -> dict[str, Any]:
        return {
            "session_path": str(self.session_path), "qa_root": str(self.qa_root),
            "adb_path": str(self.adb_path), "sdk_root": str(self.sdk_root),
            "adb_server_port": self.adb_server_port, "adb_serial": self.adb_serial,
            "device_id": self.device_id, "session_id": self.session_id,
            "epoch": self.epoch, "process_id": self.process_id, "avd_name": self.avd_name,
            "grpc_port": self.grpc_port,
            "process_executable_path": str(self.process_executable_path),
            "process_start_signature": self.process_start_signature,
            "discovery_path": str(self.discovery_path),
            "avd_directory": str(self.avd_directory) if self.avd_directory else None,
            "process_uid": self.process_uid,
        }


@dataclasses.dataclass(frozen=True)
class Profile:
    name: str
    density: int
    font_scale: str


PROFILES = (
    Profile("baseline-320-font1", 320, "1.0"),
    Profile("high-640-font2", 640, "2.0"),
)
PROFILE_BY_NAME = {profile.name: profile for profile in PROFILES}


def select_profiles(requested: Sequence[str] | None) -> tuple[Profile, ...]:
    """Resolve repeatable CLI profile names without silently duplicating work."""
    if not requested:
        return PROFILES
    selected: list[Profile] = []
    seen: set[str] = set()
    for name in requested:
        profile = PROFILE_BY_NAME.get(name)
        if profile is None:
            # argparse rejects this for the CLI; keeping the check here also
            # protects callers that use the runner as a Python module.
            raise QAError(f"unknown profile: {name}")
        if name in seen:
            raise QAError(f"duplicate profile selector: {name}")
        seen.add(name)
        selected.append(profile)
    return tuple(selected)


@dataclasses.dataclass
class RestoreState:
    density_override: int | None
    physical_density: int
    font_scale: str | None
    night_mode: str | None
    system_locales: str | None
    interactive: bool
    camera_permission: str
    notification_permission: str
    package_preexisting: bool = False
    package_matches_artifact: bool = False
    installed_by_run: bool = False
    install_attempted: bool = False
    install_reconciliation: dict[str, Any] | None = None
    restore_errors: list[str] = dataclasses.field(default_factory=list)


@dataclasses.dataclass(frozen=True)
class SemanticMatch:
    package: str
    label: str
    bounds: tuple[int, int, int, int]
    clickable: bool
    enabled: bool


@dataclasses.dataclass(frozen=True)
class PowerGlobalActionsMatch:
    """Native Global Actions label plus its clickable action ancestor."""

    package: str
    label: str
    # Capture uses the actual clickable action container as the target bounds,
    # while label_bounds records the non-clickable TextView that proved the
    # requested action was present.
    bounds: tuple[int, int, int, int]
    clickable: bool
    enabled: bool
    label_bounds: tuple[int, int, int, int]
    label_resource_id: str
    root_resource_id: str
    root_bounds: tuple[int, int, int, int]
    viewport: tuple[int, int, int, int]
    owner_package: str
    owner_uid: int
    owner_session: str
    focused_window: str
    minimum_target_px: int


@dataclasses.dataclass(frozen=True)
class MediaCarouselMatch:
    """Native AOSP media carousel ownership and semantic evidence."""

    focused_package: str
    scroller_bounds: tuple[int, int, int, int]
    carousel_bounds: tuple[int, int, int, int]
    controls_bounds: tuple[int, int, int, int]
    title: str
    semantic_match: SemanticMatch


@dataclasses.dataclass(frozen=True)
class NotificationStackMatch:
    """Native SystemUI notification-stack ownership and geometry evidence."""

    focused_package: str
    stack_bounds: tuple[int, int, int, int]
    visible_row_bounds: tuple[tuple[int, int, int, int], ...]


@dataclasses.dataclass(frozen=True)
class RecentsSurfaceMatch:
    """Quickstep RecentsActivity plus its native overview/task anchors."""

    focused_component: str
    overview_bounds: tuple[int, int, int, int]
    task_bounds: tuple[int, int, int, int]
    screenshot: SemanticMatch


@dataclasses.dataclass(frozen=True)
class SurfaceSpec:
    focus_packages: frozenset[str]
    node_packages: frozenset[str]
    labels: tuple[str, ...]
    clickable: bool = False
    node_focus_mappings: frozenset[tuple[str, str]] = frozenset()


@dataclasses.dataclass(frozen=True)
class VolumeOverlayMatch:
    """Bounded ownership evidence for AOSP's non-focusable VolumeDialog."""

    identity: str
    focused_package: str
    has_surface: bool
    ready_for_display: bool
    visible: bool
    type_value: int | None
    owner_uid: int | None
    owner_package: str | None
    type_name: str | None = None
    owner_session: str | None = None
    owner_session_package: str | None = None


@dataclasses.dataclass(frozen=True)
class EdgeNavigationSwipe:
    """A bounded edge swipe derived from the current probe hierarchy.

    Coordinates are intentionally kept as evidence.  The runner never falls
    back to a guessed screen point when it cannot find a semantic empty lane.
    """

    direction: str
    coordinates: tuple[int, int, int, int, int]
    display_viewport: tuple[int, int, int, int]
    safe_viewport: tuple[int, int, int, int]
    scroll_container: tuple[int, int, int, int]
    obstacle_count: int


HOME_SURFACE_SPEC = SurfaceSpec(
    frozenset(LAUNCHER_PACKAGES), frozenset(LAUNCHER_PACKAGES),
    ("Files", "Play Store", "Settings"),
)


@dataclasses.dataclass(frozen=True)
class ADBResult:
    argv: tuple[str, ...]
    returncode: int
    stdout: str
    stderr: str


def utc_now() -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def atomic_write_json(path: Path, value: Mapping[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    temporary.write_text(json.dumps(value, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    temporary.replace(path)
    try:
        os.chmod(path, 0o600)
    except OSError:
        pass


def prepare_output_directory(path: Path) -> Path:
    """Create an output directory only when it is absent or genuinely empty.

    A reused directory could mix captures from two guests or two sessions.  It
    is therefore a safety error, even when the old files appear harmless.
    """
    resolved = path.expanduser().resolve()
    if resolved.exists():
        if not resolved.is_dir():
            raise QAError(f"output path is not a directory: {resolved}")
        try:
            has_entries = next(resolved.iterdir(), None) is not None
        except OSError as exc:
            raise QAError(f"could not inspect output directory: {resolved}") from exc
        if has_entries:
            raise QAError(f"output directory must be empty: {resolved}")
    else:
        try:
            resolved.mkdir(parents=True)
        except OSError as exc:
            raise QAError(f"could not create output directory: {resolved}") from exc
    return resolved


def file_url_path(value: Any, label: str, *, require_exists: bool = True,
                  reject_symlink: bool = False) -> Path:
    if not isinstance(value, str) or not value:
        raise FenceError(f"{label} is missing")
    parsed = urllib.parse.urlparse(value)
    if parsed.scheme not in ("", "file") or parsed.netloc not in ("", "localhost"):
        raise FenceError(f"{label} is not a local path")
    raw = urllib.parse.unquote(parsed.path if parsed.scheme == "file" else value)
    path = Path(raw).expanduser()
    if not path.is_absolute():
        raise FenceError(f"{label} is not absolute")
    if reject_symlink and path.is_symlink():
        raise FenceError(f"{label} must not be a symlink")
    path = path.resolve()
    if require_exists and not path.exists():
        raise FenceError(f"{label} does not exist: {path}")
    return path


def required_uuid(value: Any, label: str) -> str:
    if not isinstance(value, str) or not UUID_RE.fullmatch(value):
        raise FenceError(f"{label} is not a UUID")
    return value


def parse_session(path: Path) -> tuple[dict[str, Any], dict[str, Any]]:
    try:
        raw = json.loads(path.read_text(encoding="utf-8"))
        nested = raw["session"]
    except (OSError, UnicodeError, json.JSONDecodeError, KeyError, TypeError) as exc:
        raise FenceError(f"invalid managed session metadata: {path}") from exc
    if not isinstance(raw, dict) or not isinstance(nested, dict):
        raise FenceError("managed session metadata is not an object")
    return raw, nested


def load_session(path: Path) -> SessionBinding:
    session_path = path.expanduser().resolve(strict=True)
    raw, nested = parse_session(session_path)
    device_id = required_uuid(nested.get("deviceID"), "session deviceID")
    epoch = required_uuid(nested.get("epoch"), "session epoch")
    session_id = str(nested.get("sessionID", epoch)).strip()
    if not session_id or any(ch.isspace() for ch in session_id):
        raise FenceError("session sessionID is invalid")
    try:
        process_id = int(nested["processID"])
        grpc_port = int(nested["grpcPort"])
        top_port = int(raw["adbServerPort"])
        nested_port = int(nested.get("adbServerPort", top_port))
    except (KeyError, TypeError, ValueError) as exc:
        raise FenceError("session process/port metadata is invalid") from exc
    if top_port != nested_port or not PRIVATE_ADB_PORT_MIN <= top_port <= 65535:
        raise FenceError("session adbServerPort is not a private non-default port")
    adb_serial = str(nested.get("adbSerial", "")).strip()
    avd_name = str(raw.get("avdName", "")).strip()
    if process_id <= 0 or not adb_serial or not avd_name or not 1 <= grpc_port <= 65535:
        raise FenceError("session device/process identity is incomplete")

    adb_path = file_url_path(raw.get("adb_path"), "adb_path", reject_symlink=True)
    sdk_root = file_url_path(raw.get("sdk_root"), "sdk_root")
    canonical_adb = (sdk_root / "platform-tools" / "adb").resolve()
    if adb_path != canonical_adb or not os.access(adb_path, os.X_OK):
        raise FenceError("session adb_path is not the canonical sdk_root platform-tools/adb")
    process_path = file_url_path(
        raw.get("process_executable_path"), "process_executable_path", reject_symlink=True
    )
    if not process_path.is_file() or not os.access(process_path, os.X_OK):
        raise FenceError("session process_executable_path is not executable")
    process_signature = str(raw.get("process_start_signature", "")).strip()
    if not process_signature:
        raise FenceError("session process_start_signature is missing")
    avd_directory_value = raw.get("avdDirectory")
    avd_directory = None
    if avd_directory_value is not None:
        avd_directory = file_url_path(avd_directory_value, "avdDirectory")
    process_uid_value = raw.get("process_uid")
    try:
        process_uid = int(process_uid_value)
    except (TypeError, ValueError) as exc:
        raise FenceError("session process_uid is invalid") from exc
    if process_uid <= 0:
        raise FenceError("session process_uid is invalid")

    try:
        qa_root = session_path.parents[4]
        runtime_root = qa_root / "Runtime"
        if session_path.parent.parent.parent.parent != runtime_root:
            raise FenceError("session is outside a managed QA Runtime tree")
        if qa_root not in adb_path.parents or qa_root not in process_path.parents:
            raise FenceError("session tools are outside the selected QA store")
        if avd_directory is not None and qa_root not in avd_directory.parents:
            raise FenceError("session avdDirectory is outside the selected QA store")
    except IndexError as exc:
        raise FenceError("session path is not under a managed QA store") from exc

    discovery_path = (
        Path.home() / "Library/Caches/TemporaryItems/avd/running"
        / f"pid_{process_id}.ini"
    )
    return SessionBinding(
        session_path=session_path, qa_root=qa_root, adb_path=adb_path, sdk_root=sdk_root,
        adb_server_port=top_port, adb_serial=adb_serial, device_id=device_id,
        session_id=session_id, epoch=epoch, process_id=process_id, avd_name=avd_name,
        grpc_port=grpc_port, process_executable_path=process_path,
        process_start_signature=process_signature, discovery_path=discovery_path,
        avd_directory=avd_directory, process_uid=process_uid,
    )


def same_session_identity(expected: SessionBinding, observed: SessionBinding) -> bool:
    return expected.identity() == observed.identity()


def process_output(pid: int, field: str) -> str:
    try:
        result = subprocess.run(["ps", "-p", str(pid), "-o", f"{field}="],
                                capture_output=True, text=True, timeout=5, check=False)
    except (OSError, subprocess.SubprocessError) as exc:
        raise FenceError(f"could not inspect managed process {pid}") from exc
    value = result.stdout.strip()
    if result.returncode != 0 or not value:
        raise FenceError(f"managed process {pid} is not alive")
    return value


def shell_command_tokens(command: str, label: str) -> list[str]:
    try:
        tokens = shlex.split(command)
    except ValueError as exc:
        raise FenceError(f"{label} is not valid shell syntax") from exc
    if not tokens:
        raise FenceError(f"{label} is empty")
    return tokens


def exact_option_values(tokens: Sequence[str], option: str) -> list[str | None]:
    values: list[str | None] = []
    for index, token in enumerate(tokens):
        if token == option:
            values.append(tokens[index + 1] if index + 1 < len(tokens) else None)
        elif token.startswith(option + "="):
            values.append(token[len(option) + 1:])
    return values


def require_one_exact_option(tokens: Sequence[str], option: str, expected: str,
                             label: str) -> None:
    values = exact_option_values(tokens, option)
    if values != [expected]:
        raise FenceError(f"{label} does not contain exactly {option} {expected!r}")


def require_exact_flag(tokens: Sequence[str], flag: str, label: str) -> None:
    if tokens.count(flag) != 1 or any(token.startswith(flag + "=") for token in tokens):
        raise FenceError(f"{label} does not contain exactly the {flag} flag")


def verify_process(binding: SessionBinding) -> str:
    try:
        os.kill(binding.process_id, 0)
    except OSError as exc:
        raise FenceError(f"managed process {binding.process_id} is not alive") from exc
    command = process_output(binding.process_id, "command")
    command_tokens = shell_command_tokens(command, "managed process command")
    if command_tokens[0] != str(binding.process_executable_path):
        raise FenceError("managed process executable path no longer matches selected session")
    require_one_exact_option(command_tokens, "-avd", binding.avd_name,
                             "managed process AVD argument")
    require_one_exact_option(command_tokens, "-grpc", str(binding.grpc_port),
                             "managed process gRPC argument")
    require_exact_flag(command_tokens, "-grpc-use-token", "managed process token mode")
    observed_start = process_output(binding.process_id, "lstart")
    # BSD ps pads a single-digit day of month. The runtime stores the same
    # timestamp with collapsed whitespace; compare its fields without changing
    # the PID, executable, AVD, gRPC or actual timestamp checks above.
    if observed_start.split() != binding.process_start_signature.split():
        raise FenceError("managed process start signature changed")
    return command


def verify_discovery(binding: SessionBinding) -> dict[str, Any]:
    path = binding.discovery_path
    if path.is_symlink():
        raise FenceError("managed gRPC discovery file must not be a symlink")
    if not path.is_file():
        raise FenceError(f"managed gRPC discovery file is missing: {path}")
    try:
        discovery_stat = path.stat()
        session_stat = binding.session_path.stat()
    except OSError as exc:
        raise FenceError("managed gRPC discovery/session metadata cannot be stat'ed") from exc
    expected_owner = binding.process_uid
    if expected_owner is None:
        raise FenceError("session process owner is unavailable")
    if discovery_stat.st_uid != expected_owner:
        raise FenceError("managed gRPC discovery owner does not match the session process")
    if (discovery_stat.st_mode & 0o777) != 0o600:
        raise FenceError("managed gRPC discovery file mode is not exactly 0600")
    if discovery_stat.st_mtime_ns < session_stat.st_mtime_ns:
        raise FenceError("managed gRPC discovery file predates the selected session metadata")
    values: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if separator:
            values[key.strip().lower()] = value.strip()
    if values.get("grpc.port") != str(binding.grpc_port):
        raise FenceError("managed gRPC discovery port changed")
    token = values.get("grpc.token", "")
    if not token or token.casefold() in NULL_VALUES:
        raise FenceError("managed gRPC discovery token is missing")
    command = values.get("cmdline", "")
    command_tokens = shell_command_tokens(command, "managed gRPC discovery cmdline")
    if command_tokens[0] != str(binding.process_executable_path):
        raise FenceError("managed gRPC discovery executable path does not match the session")
    require_one_exact_option(command_tokens, "-avd", binding.avd_name,
                             "managed gRPC discovery AVD argument")
    require_one_exact_option(command_tokens, "-grpc", str(binding.grpc_port),
                             "managed gRPC discovery gRPC argument")
    require_exact_flag(command_tokens, "-grpc-use-token", "managed gRPC discovery token mode")
    if binding.avd_directory is not None:
        discovered_avd = values.get("avd.dir", "")
        if not discovered_avd or Path(discovered_avd).expanduser().resolve() != binding.avd_directory:
            raise FenceError("managed gRPC discovery AVD directory does not match the session")
    discovered_serial = values.get("port.serial", "")
    expected_serial = binding.adb_serial.removeprefix("emulator-")
    if discovered_serial not in {binding.adb_serial, expected_serial}:
        raise FenceError("managed gRPC discovery serial does not match the session")
    launcher_dir = values.get("launcher.dir", "")
    expected_launcher = binding.process_executable_path.parents[2]
    if launcher_dir and Path(launcher_dir).expanduser().resolve() != expected_launcher:
        raise FenceError("managed gRPC discovery launcher does not match the process")
    return {
        "path": str(path), "grpc_port": int(values["grpc.port"]),
        "token_present": True, "token_mode_consistent": True,
        "owner_uid": discovery_stat.st_uid, "mode": oct(discovery_stat.st_mode & 0o777),
        "mtime_ns": discovery_stat.st_mtime_ns, "session_mtime_ns": session_stat.st_mtime_ns,
        "process_command_consistent": True,
        "authentication_proof": "not_proven; this runner uses private ADB only and makes no gRPC RPC",
        "authenticated": False,
        "token_source": "managed discovery file; token value is not retained",
    }


def parse_density(output: str) -> tuple[int | None, int | None]:
    physical = re.search(r"Physical density:\s*(\d+)", output)
    override = re.search(r"Override density:\s*(\d+)", output)
    return (int(override.group(1)) if override else None,
            int(physical.group(1)) if physical else None)


def parse_interactive(output: str) -> bool | None:
    # Android 16 reports global wakefulness rather than mInteractive. Only
    # read Power Manager State: later display/group/session observers can
    # contain numeric wakefulness or historical interactive values.
    # PowerManagerInternal.isInteractive: Awake and Dreaming are interactive.
    # https://android.googlesource.com/platform/frameworks/base/+/refs/heads/main/core/java/android/os/PowerManagerInternal.java
    marker = re.search(r"(?m)^Power Manager State:\s*$", output)
    if marker is not None:
        lines: list[str] = []
        for line in output[marker.end():].splitlines():
            if line and not line[0].isspace():
                break
            lines.append(line)
        state = "\n".join(lines)
        wakefulness = re.findall(r"(?m)^\s{2}mWakefulness=(\w+)\s*$", state)
        values = {"Awake": True, "Dreaming": True, "Dozing": False, "Asleep": False}
        if len(wakefulness) != 1 or wakefulness[0] not in values:
            return None
        result = values[wakefulness[0]]
        explicit = INTERACTIVE_RE.findall(state)
        if any((value == "true") != result for value in explicit):
            return None
        return result
    # Retain the legacy explicit field, without treating mIsInteractive in a
    # nested Wakefulness Session Observer as the global device state.
    matches = re.findall(r"(?m)^[ \t]{0,2}mInteractive=(true|false)[ \t]*$", output)
    if not matches or len(set(matches)) != 1:
        return None
    return matches[0] == "true"


def parse_keyguard_showing(*outputs: str) -> bool | None:
    """Read the global keyguard state from bounded Window/Activity dumps.

    Android's dumps expose the same state under slightly different field
    names across builds.  A missing field, or contradictory values from the
    two authoritative dumps, is deliberately unknown; a stale/partial dump
    must not be treated as an unlocked or locked screen.
    """
    values = [
        match.group(1).casefold() == "true"
        for output in outputs
        for match in KEYGUARD_SHOWING_RE.finditer(output)
    ]
    if not values or len(set(values)) != 1:
        return None
    return values[0]


def parse_long_press_power_behavior(window_dump: str) -> str | None:
    """Return the effective long-press power policy when it is unambiguous."""
    values = {match.group(1).upper() for match in LONG_PRESS_POWER_BEHAVIOR_RE.finditer(window_dump)}
    if len(values) != 1:
        return None
    return next(iter(values))


def normal_setting(value: str) -> str | None:
    value = value.strip()
    return None if value in {"", "null", "none", "NULL"} else value


def parse_probe_permission(output: str, permission: str, user_id: int) -> str:
    """Read an explicit per-user grant; requested permissions are not grants."""
    if "Unable to find package" in output:
        return "not_installed"
    # A full package dump also has Queries/User sections. Only the exact
    # Package record owns runtime grants; later User labels are not grants.
    headers = list(re.finditer(
        r"(?m)^(?P<indent>[ \t]*)Package \[" + re.escape(PACKAGE) + r"\][^\n]*", output
    ))
    if len(headers) != 1:
        return "unknown"
    header = headers[0]
    indent = len(header.group("indent").expandtabs())
    body = []
    for line in output[header.end():].splitlines():
        if line.strip() and len(line) - len(line.lstrip()) <= indent:
            break
        body.append(line)
    output = "\n".join(body)
    users = list(re.finditer(r"(?m)^\s*User (\d+):[^\n]*", output))
    blocks = []
    for index, match in enumerate(users):
        if int(match.group(1)) == user_id:
            end = users[index + 1].start() if index + 1 < len(users) else len(output)
            blocks.append(output[match.end():end])
    if len(blocks) != 1:
        return "unknown"
    values = re.findall(
        r"(?m)^\s*" + re.escape(permission) + r": granted=(true|false)(?:[, \t]|$)",
        blocks[0],
    )
    if not values or len(set(values)) != 1:
        return "unknown"
    return "granted" if values[0] == "true" else "denied"


def effective_float(value: str | None) -> float | None:
    if value is None:
        return None
    try:
        return float(value)
    except ValueError:
        return None


def permission_action_min_px(density: int) -> int:
    """Convert the native 48dp action target to whole display pixels.

    The caller must provide the density observed from the fenced guest
    session.  There is deliberately no fallback to the host display, profile
    name, or an inferred screenshot scale.
    """
    if not isinstance(density, int) or density <= 0:
        raise ValueError("permission action density must be a positive integer")
    return (
        MIN_PERMISSION_ACTION_DP * density + ANDROID_BASELINE_DPI - 1
    ) // ANDROID_BASELINE_DPI


def parse_bounds(value: str) -> tuple[int, int, int, int] | None:
    match = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", value.strip())
    if match is None:
        return None
    left, top, right, bottom = (int(item) for item in match.groups())
    if right <= left or bottom <= top:
        return None
    return left, top, right, bottom


def bounds_intersect(first: tuple[int, int, int, int],
                     second: tuple[int, int, int, int]) -> bool:
    return (
        min(first[2], second[2]) > max(first[0], second[0])
        and min(first[3], second[3]) > max(first[1], second[1])
    )


def bounds_fully_contained(inner: tuple[int, int, int, int],
                           outer: tuple[int, int, int, int]) -> bool:
    return (
        outer[0] <= inner[0] and outer[1] <= inner[1]
        and inner[2] <= outer[2] and inner[3] <= outer[3]
    )


def xml_root(xml_bytes: bytes) -> ET.Element:
    try:
        return ET.fromstring(xml_bytes)
    except ET.ParseError as exc:
        raise SurfaceError("UiAutomator returned malformed XML") from exc


def xml_viewport(xml_bytes: bytes) -> tuple[int, int, int, int] | None:
    """Return the producer's screen viewport from the hierarchy bounds.

    UiAutomator on this Android 16 guest omits `visible-to-user` on ordinary
    nodes.  The root content node's positive bounds are the producer-level
    viewport, so they are the stable visibility signal we can use without
    inventing an attribute that the producer did not emit.
    """
    root = xml_root(xml_bytes)
    children = list(root)
    for child in children:
        bounds = parse_bounds(child.attrib.get("bounds", ""))
        if bounds is not None:
            return bounds
    candidates = [
        bounds for node in root.iter()
        if (bounds := parse_bounds(node.attrib.get("bounds", ""))) is not None
    ]
    if not candidates:
        return None
    left = min(item[0] for item in candidates)
    top = min(item[1] for item in candidates)
    right = max(item[2] for item in candidates)
    bottom = max(item[3] for item in candidates)
    return (left, top, right, bottom)


def xml_nodes(xml_bytes: bytes) -> Iterable[ET.Element]:
    return xml_root(xml_bytes).iter()


def node_label(node: ET.Element) -> str:
    return " ".join(value.strip() for value in
                    (node.attrib.get("text", ""), node.attrib.get("content-desc", ""))
                    if value.strip())


def node_visible(node: ET.Element, *, require_clickable: bool,
                 viewport: tuple[int, int, int, int] | None = None) -> bool:
    visibility = node.attrib.get("visible-to-user")
    if visibility is not None and visibility.casefold() == "false":
        return False
    if visibility is not None and visibility.casefold() != "true":
        return False
    enabled = node.attrib.get("enabled")
    if enabled is not None and enabled.casefold() == "false":
        return False
    if require_clickable and node.attrib.get("clickable", "false").casefold() != "true":
        return False
    bounds = parse_bounds(node.attrib.get("bounds", ""))
    return bounds is not None and (viewport is None or bounds_fully_contained(bounds, viewport))


def label_matches(label: str, expected: Sequence[str]) -> bool:
    folded = label.casefold()
    return any(item.casefold() in folded for item in expected)


def find_visible_semantic_node(xml_bytes: bytes, *, packages: Iterable[str],
                               labels: Sequence[str], require_clickable: bool = False,
                               viewport: tuple[int, int, int, int] | None = None) -> SemanticMatch | None:
    allowed = {item.casefold() for item in packages}
    viewport = xml_viewport(xml_bytes) if viewport is None else viewport
    for node in xml_nodes(xml_bytes):
        package = node.attrib.get("package", "").casefold()
        label = node_label(node)
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if package not in allowed or not label or bounds is None:
            continue
        if not label_matches(label, labels) or not node_visible(
            node, require_clickable=require_clickable, viewport=viewport
        ):
            continue
        return SemanticMatch(
            package=node.attrib.get("package", ""), label=label, bounds=bounds,
            clickable=node.attrib.get("clickable", "false").casefold() == "true",
            enabled=node.attrib.get("enabled", "true").casefold() != "false",
        )
    return None


def find_visible_permission_action(
    xml_bytes: bytes, *, labels: Sequence[str], density: int,
) -> SemanticMatch | None:
    """Find a fully visible native permission action with a 48dp target.

    UiAutomator reports the currently visible intersection for a clipped
    button.  Containment in the screen and PermissionController ScrollView
    therefore does not establish that the native action target is usable.  The
    minimum is evaluated from the actual fenced display density supplied by
    the caller; a missing or inferred density is never accepted.
    """
    minimum_px = permission_action_min_px(density)
    viewport = xml_viewport(xml_bytes)
    # A settled dialog may use the native ScrollView class while reporting
    # ``scrollable=false`` because all actions already fit.  That is enough
    # for containment of an already visible action; gesture derivation below
    # continues to use find_permission_scroll_container(), which requires
    # actual scrollability.
    container = _find_permission_container(xml_bytes, require_scrollable=False)
    if viewport is None or container is None:
        return None
    allowed = {item.casefold() for item in PERMISSION_PACKAGES}
    for node in xml_nodes(xml_bytes):
        package = node.attrib.get("package", "").casefold()
        label = node_label(node)
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if package not in allowed or not label or bounds is None:
            continue
        if not label_matches(label, labels):
            continue
        if not node_visible(node, require_clickable=True, viewport=viewport):
            continue
        if not bounds_fully_contained(bounds, container):
            continue
        width = bounds[2] - bounds[0]
        height = bounds[3] - bounds[1]
        if width < minimum_px or height < minimum_px:
            continue
        return SemanticMatch(
            package=node.attrib.get("package", ""), label=label,
            bounds=bounds, clickable=True,
            enabled=node.attrib.get("enabled", "true").casefold() != "false",
        )
    return None


def _resource_id(node: ET.Element) -> str:
    return node.attrib.get("resource-id", "").rsplit("/", 1)[-1]


def media_carousel_acceptance(window_dump: str, xml_bytes: bytes) -> MediaCarouselMatch:
    """Accept the actual AOSP QS media carousel without requiring a row.

    Android 16 renders media controls in ``media_carousel`` rather than as an
    ``expandableNotificationRow``.  The carousel is still bound to the real
    SystemUI owner, exact native resource IDs, the probe's exact media title,
    and the separately verified notification/MediaSession records.
    """
    current = focused_package(window_dump)
    if current is None or current.casefold() != "com.android.systemui":
        raise SurfaceError(
            "media carousel focused owner is not com.android.systemui: "
            f"observed={current!r}"
        )
    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        raise SurfaceError("media carousel hierarchy has no producer viewport")
    nodes = list(xml_nodes(xml_bytes))
    system_ui = "com.android.systemui"

    def candidates(resource_id: str) -> list[ET.Element]:
        return [
            node for node in nodes
            if node.attrib.get("package", "").casefold() == system_ui.casefold()
            and _resource_id(node) == resource_id
            and node_visible(node, require_clickable=False, viewport=viewport)
        ]

    scrollers = candidates(MEDIA_CAROUSEL_SCROLLER_RESOURCE_ID)
    carousels = candidates(MEDIA_CAROUSEL_RESOURCE_ID)
    controls = candidates(MEDIA_CONTROLS_RESOURCE_ID)
    if len(scrollers) != 1 or len(carousels) != 1 or len(controls) != 1:
        raise SurfaceError(
            "media carousel native anchors are missing or ambiguous: "
            f"scroller={len(scrollers)} carousel={len(carousels)} controls={len(controls)}"
        )
    scroller = scrollers[0]
    carousel = carousels[0]
    control = controls[0]
    scroller_bounds = parse_bounds(scroller.attrib.get("bounds", ""))
    carousel_bounds = parse_bounds(carousel.attrib.get("bounds", ""))
    control_bounds = parse_bounds(control.attrib.get("bounds", ""))
    assert scroller_bounds is not None and carousel_bounds is not None and control_bounds is not None
    if not bounds_fully_contained(carousel_bounds, scroller_bounds):
        raise SurfaceError("media carousel is not contained by its native scroller")
    if not bounds_fully_contained(control_bounds, carousel_bounds):
        raise SurfaceError("media controls are not contained by the native carousel")
    if control.attrib.get("content-desc", "") != MEDIA_CONTENT_DESCRIPTION:
        raise SurfaceError("media controls content description is not the owned exact title")

    titles = [
        node for node in nodes
        if node.attrib.get("package", "").casefold() == system_ui.casefold()
        and _resource_id(node) == MEDIA_HEADER_TITLE_RESOURCE_ID
        and node.attrib.get("text", "") == MEDIA_TITLE
        and node_visible(node, require_clickable=False, viewport=viewport)
        and (title_bounds := parse_bounds(node.attrib.get("bounds", ""))) is not None
        and bounds_fully_contained(title_bounds, control_bounds)
    ]
    if len(titles) != 1:
        raise SurfaceError(
            "owned media header title is missing or ambiguous: "
            f"matches={len(titles)}"
        )
    semantic = SemanticMatch(
        package=control.attrib.get("package", system_ui),
        label=MEDIA_CONTENT_DESCRIPTION,
        bounds=control_bounds,
        clickable=control.attrib.get("clickable", "false").casefold() == "true",
        enabled=control.attrib.get("enabled", "true").casefold() != "false",
    )
    if not semantic.enabled:
        raise SurfaceError("owned media controls are disabled")
    return MediaCarouselMatch(
        focused_package=current,
        scroller_bounds=scroller_bounds,
        carousel_bounds=carousel_bounds,
        controls_bounds=control_bounds,
        title=MEDIA_TITLE,
        semantic_match=semantic,
    )


def _find_permission_container(
    xml_bytes: bytes, *, require_scrollable: bool,
) -> tuple[int, int, int, int] | None:
    """Find the native PermissionController grant container, fail closed.

    The 640dp/large-font permission dialog keeps its action buttons below the
    viewport.  Visible-action containment may use a settled native
    PermissionController ScrollView even when it reports ``scrollable=false``;
    input gestures require ``require_scrollable=True``.
    """
    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        return None
    allowed = {item.casefold() for item in PERMISSION_PACKAGES}
    candidates: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() not in allowed:
            continue
        if node.attrib.get("class", "").casefold() not in PERMISSION_SCROLL_CLASSES:
            continue
        if require_scrollable and node.attrib.get("scrollable", "false").casefold() != "true":
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not node_visible(node, require_clickable=False, viewport=viewport):
            continue
        if bounds[2] - bounds[0] < 96 or bounds[3] - bounds[1] < 96:
            continue
        descendant_ids = {
            _resource_id(descendant)
            for descendant in node.iter()
            if descendant.attrib.get("package", "").casefold() in allowed
        }
        if not descendant_ids.intersection(PERMISSION_ROOT_RESOURCE_IDS):
            continue
        candidates.append(bounds)
    if len(candidates) != 1:
        return None
    return candidates[0]


def find_permission_scroll_container(xml_bytes: bytes) -> tuple[int, int, int, int] | None:
    """Find the fresh, scrollable PermissionController grant ScrollView."""
    return _find_permission_container(xml_bytes, require_scrollable=True)


def permission_scroll_swipe(xml_bytes: bytes) -> tuple[int, int, int, int, int] | None:
    """Derive a bounded upward swipe wholly inside the owned dialog scrollview."""
    bounds = find_permission_scroll_container(xml_bytes)
    if bounds is None:
        return None
    left, top, right, bottom = bounds
    height = bottom - top
    margin = max(24, min(64, height // 8))
    start_y, end_y = bottom - margin, top + margin
    if start_y <= end_y:
        return None
    x = (left + right) // 2
    if not (left <= x <= right and top <= end_y < start_y <= bottom):
        return None
    return x, start_y, x, end_y, 250


def permission_scroll_signature(
    xml_bytes: bytes,
) -> tuple[tuple[str, str, tuple[int, int, int, int], str], ...]:
    """Return fresh PermissionController geometry used to prove scroll progress."""
    container = find_permission_scroll_container(xml_bytes)
    if container is None:
        return ()
    allowed = {item.casefold() for item in PERMISSION_PACKAGES}
    entries: list[tuple[str, str, tuple[int, int, int, int], str]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() not in allowed:
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not bounds_intersect(bounds, container):
            continue
        entries.append((
            _resource_id(node), node_label(node), bounds, node.attrib.get("class", ""),
        ))
    return tuple(entries)


def find_probe_scroll_container(xml_bytes: bytes) -> tuple[int, int, int, int] | None:
    """Return the package-owned, scrollable native probe container.

    The probe deliberately uses the platform ``ScrollView`` without a custom
    resource ID.  Identify it from the fresh UiAutomator hierarchy, its
    package, its native class, and ``scrollable=true``.  The bounds must be
    fully inside the producer viewport before they can be used for an input
    gesture; this keeps a stale or foreign scroll node from supplying
    coordinates.
    """
    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        return None
    candidates: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        class_name = node.attrib.get("class", "").casefold()
        is_scroll_view = class_name in {"android.widget.scrollview", "android.widget.nestedscrollview"}
        if not is_scroll_view or node.attrib.get("scrollable", "false").casefold() != "true":
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not node_visible(node, require_clickable=False, viewport=viewport):
            continue
        if bounds[2] - bounds[0] < 96 or bounds[3] - bounds[1] < 96:
            continue
        candidates.append(bounds)
    if not candidates:
        return None
    return max(candidates, key=lambda value: (value[2] - value[0]) * (value[3] - value[1]))


def find_probe_edge_surface(xml_bytes: bytes) -> tuple[int, int, int, int] | None:
    """Find the dedicated non-scrollable surface used by edge-navigation QA.

    The regular probe intentionally owns a full-screen ScrollView.  The
    physical edge check launches a separate mode with a package-owned
    FrameLayout marker instead, so an ADB swipe cannot be consumed by the
    probe's accessibility form.  The surface is identified by its exact
    content description and must be a visible, non-scrollable native node.
    """
    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        return None
    candidates: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        if node.attrib.get("content-desc", "") != EDGE_SURFACE_DESCRIPTION:
            continue
        if node.attrib.get("scrollable", "false").casefold() == "true":
            continue
        class_name = node.attrib.get("class", "").casefold()
        if class_name != "android.widget.framelayout":
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not node_visible(node, require_clickable=False, viewport=viewport):
            continue
        if bounds[2] - bounds[0] < 96 or bounds[3] - bounds[1] < 96:
            continue
        candidates.append(bounds)
    if len(candidates) != 1:
        return None
    return candidates[0]


def _rect_with_empty_edges(value: str) -> tuple[int, int, int, int] | None:
    """Parse a WMS rectangle, allowing zero-width/height inset rectangles."""
    match = re.fullmatch(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", value.strip())
    if match is None:
        return None
    left, top, right, bottom = (int(item) for item in match.groups())
    if right < left or bottom < top:
        return None
    return left, top, right, bottom


def _xml_rotation_degrees(xml_bytes: bytes) -> int:
    """Read UiAutomator's quarter-turn rotation marker."""
    value = xml_root(xml_bytes).attrib.get("rotation", "0")
    try:
        return (int(value) % 4) * 90
    except ValueError as exc:
        raise SurfaceError(
            f"UiAutomator returned an invalid rotation marker: {value!r}"
        ) from exc


def focused_window_content_viewport(
    window_dump: str, viewport: tuple[int, int, int, int], rotation_degrees: int,
) -> tuple[int, int, int, int] | None:
    """Return the focused probe window's inset-safe content frame.

    Android 16's ``mDecorInsetsInfo`` reports the app frame separately from
    the producer hierarchy. The hierarchy can still expose a ScrollView at
    ``[0,0][1600,900]`` while the focused app's safe frame starts at y=96.
    Input derived from the former can finish in the status bar and controls
    partially covered by that bar can look valid to UiAutomator. Bind the
    frame to the exact focused probe component and fail closed when WMS does
    not expose a matching rotation record.
    """
    focus = focused_component(window_dump)
    if focus is None or _normalized_component(focus) != _normalized_component(ACTIVITY):
        return None
    # Older/trimmed WMS diagnostics used by compatibility harnesses can omit
    # the optional decor-insets section entirely. Preserve their existing
    # producer viewport; a present but unparsable section remains fail-closed.
    if "mDecorInsetsInfo:" not in window_dump:
        return viewport
    wanted = rotation_degrees % 360
    rotation_pattern = re.compile(
        rf"^\s*ROTATION_{wanted}=\{{(?P<body>[^\n}}]*)\}}\s*$"
    )
    line = next(
        (match.group("body") for raw in window_dump.splitlines()
         if (match := rotation_pattern.match(raw))),
        None,
    )
    if line is None:
        return None

    frame_match = re.search(
        r"\boverrideConfigFrame=(\[\d+,\d+\]\[\d+,\d+\])", line,
    )
    frame = _rect_with_empty_edges(frame_match.group(1)) if frame_match else None
    if frame is None:
        insets_match = re.search(
            r"\boverrideConfigInsets=(\[\d+,\d+\]\[\d+,\d+\])", line,
        )
        insets = _rect_with_empty_edges(insets_match.group(1)) if insets_match else None
        if insets is None:
            return None
        frame = (
            viewport[0] + insets[0], viewport[1] + insets[1],
            viewport[2] - insets[2], viewport[3] - insets[3],
        )

    left = max(viewport[0], frame[0])
    top = max(viewport[1], frame[1])
    right = min(viewport[2], frame[2])
    bottom = min(viewport[3], frame[3])
    if right <= left or bottom <= top:
        return None
    return left, top, right, bottom


def probe_content_viewport(
    xml_bytes: bytes, window_dump: str | None = None,
) -> tuple[int, int, int, int] | None:
    """Return the producer viewport narrowed to the focused probe safe frame."""
    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        return None
    if window_dump is None:
        return viewport
    return focused_window_content_viewport(
        window_dump, viewport, _xml_rotation_degrees(xml_bytes),
    )


def probe_scroll_lane_x(
    xml_bytes: bytes, container: tuple[int, int, int, int],
    safe_viewport: tuple[int, int, int, int] | None = None,
) -> int:
    """Choose a horizontal lane outside the probe's padded controls.

    The probe buttons span most of the form width. Starting every gesture at
    the center can therefore put ACTION_DOWN on a clickable child. Prefer
    the native horizontal content gutter when the fresh hierarchy exposes it;
    otherwise use a small inset from the ScrollView edge.
    """
    left, _, right, _ = container
    content_lefts: list[int] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not bounds_intersect(bounds, container):
            continue
        if node_label(node) or node.attrib.get("clickable", "false").casefold() == "true":
            if left < bounds[0] < right:
                content_lefts.append(bounds[0])
    content_left = min(content_lefts, default=left + 32)
    gutter = max(8, content_left - left)
    x = left + min(24, max(8, gutter // 2))
    if safe_viewport is not None:
        x = max(safe_viewport[0] + 8, min(x, safe_viewport[2] - 8))
    return x


def probe_scroll_swipe(
    xml_bytes: bytes, window_dump: str | None = None,
) -> tuple[int, int, int, int, int] | None:
    """Derive one bounded safe-lane, half-page vertical scroll gesture."""
    bounds = find_probe_scroll_container(xml_bytes)
    if bounds is None:
        return None
    safe_viewport = probe_content_viewport(xml_bytes, window_dump)
    if safe_viewport is None:
        return None
    top = max(bounds[1], safe_viewport[1])
    bottom = min(bounds[3], safe_viewport[3])
    if bottom <= top:
        return None
    height = bottom - top
    margin = max(24, min(64, height // 8))
    start_y = bottom - margin
    distance = min(height // 2, height - 2 * margin)
    end_y = start_y - distance
    if start_y <= end_y:
        return None
    x = probe_scroll_lane_x(xml_bytes, bounds, safe_viewport)
    return x, start_y, x, end_y, 250


def probe_scroll_signature(xml_bytes: bytes) -> tuple[tuple[str, tuple[int, int, int, int], str], ...]:
    """Return semantic package-owned geometry for scroll-progress validation."""
    container = find_probe_scroll_container(xml_bytes)
    if container is None:
        return ()
    entries: list[tuple[str, tuple[int, int, int, int], str]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not bounds_intersect(bounds, container):
            continue
        entries.append((
            node_label(node), bounds, node.attrib.get("class", ""),
        ))
    return tuple(entries)


def probe_edge_signature(xml_bytes: bytes) -> tuple[tuple[str, tuple[int, int, int, int], str], ...]:
    """Return stable semantic markers for the non-scrollable edge surface."""
    surface = find_probe_edge_surface(xml_bytes)
    if surface is None:
        return ()
    entries: list[tuple[str, tuple[int, int, int, int], str]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        if node.attrib.get("content-desc", "") == EDGE_SURFACE_DESCRIPTION:
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not bounds_intersect(bounds, surface):
            continue
        label = node_label(node)
        if not label:
            continue
        entries.append((label, bounds, node.attrib.get("class", "")))
    return tuple(entries)


def probe_navigation_signature(xml_bytes: bytes) -> tuple[tuple[str, tuple[int, int, int, int], str], ...]:
    """Choose the signature matching the explicitly launched probe mode."""
    if find_probe_edge_surface(xml_bytes) is not None:
        return probe_edge_signature(xml_bytes)
    return probe_scroll_signature(xml_bytes)


def _probe_semantic_obstacles(
    xml_bytes: bytes,
    container: tuple[int, int, int, int],
    viewport: tuple[int, int, int, int],
) -> tuple[tuple[int, int, int, int], ...]:
    """Collect meaningful probe nodes that an edge gesture must avoid.

    The native ScrollView itself is deliberately excluded: it is the surface
    that owns the empty lane.  Labels, content descriptions, resource-backed
    controls, and clickable nodes remain obstacles even when UiAutomator omits
    ``visible-to-user`` on the producer's nodes.  Explicit ``false`` remains
    rejected by ``node_visible``.
    """
    obstacles: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not bounds_intersect(bounds, container):
            continue
        if not node_visible(node, require_clickable=False, viewport=viewport):
            continue
        class_name = node.attrib.get("class", "").casefold()
        is_scroll_container = (
            node.attrib.get("scrollable", "false").casefold() == "true"
            and class_name.rsplit(".", 1)[-1] in {"scrollview", "nestedscrollview"}
        )
        if is_scroll_container and bounds == container:
            continue
        resource_id = _resource_id(node)
        if not (
            node_label(node)
            or resource_id
            or node.attrib.get("clickable", "false").casefold() == "true"
        ):
            continue
        obstacles.append(bounds)
    return tuple(obstacles)


def _probe_edge_semantic_obstacles(
    xml_bytes: bytes,
    surface: tuple[int, int, int, int],
    viewport: tuple[int, int, int, int],
) -> tuple[tuple[int, int, int, int], ...]:
    """Collect only fixed markers on the non-scrollable edge surface."""
    obstacles: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        if node.attrib.get("content-desc", "") == EDGE_SURFACE_DESCRIPTION:
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not bounds_fully_contained(bounds, viewport):
            continue
        if not bounds_intersect(bounds, surface):
            continue
        if not node_visible(node, require_clickable=False, viewport=viewport):
            continue
        label = node_label(node)
        if label:
            obstacles.append(bounds)
    return tuple(obstacles)


def _probe_scrollable_nodes_intersecting(
    xml_bytes: bytes, segment: tuple[tuple[int, int], tuple[int, int]],
) -> tuple[tuple[int, int, int, int], ...]:
    """Return package-owned scrollable nodes crossed by an edge segment."""
    start, end = segment
    nodes: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() != PACKAGE.casefold():
            continue
        if node.attrib.get("scrollable", "false").casefold() != "true":
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is not None and _edge_segment_intersects(start, end, bounds):
            nodes.append(bounds)
    return tuple(nodes)


def _edge_segment_intersects(
    start: tuple[int, int], end: tuple[int, int],
    obstacle: tuple[int, int, int, int], clearance: int = 2,
) -> bool:
    """Check an axis-aligned gesture segment with a small touch clearance."""
    segment = (
        min(start[0], end[0]) - clearance,
        min(start[1], end[1]) - clearance,
        max(start[0], end[0]) + clearance,
        max(start[1], end[1]) + clearance,
    )
    return bounds_intersect(segment, obstacle)


def probe_edge_navigation_swipe(
    xml_bytes: bytes, window_dump: str, direction: str, *, edge_mode: bool = False,
) -> EdgeNavigationSwipe:
    """Derive a physical edge gesture from a fresh, owned probe hierarchy.

    The producer viewport and WMS inset-safe frame must share the relevant
    display edge.  This prevents a hidden navigation inset from turning a
    nominally bottom-edge gesture into an ordinary in-app swipe.  A bounded
    set of lanes is searched outside all current semantic probe nodes; if no
    lane exists the caller fails closed and records an incomplete result.
    """
    if direction not in EDGE_NAVIGATION_DIRECTIONS:
        raise SurfaceError(f"unsupported physical navigation direction: {direction!r}")
    display_viewport = xml_viewport(xml_bytes)
    safe_viewport = probe_content_viewport(xml_bytes, window_dump)
    if display_viewport is None or safe_viewport is None:
        raise SurfaceError("owned probe has no display or inset-safe geometry")
    if edge_mode:
        container = find_probe_edge_surface(xml_bytes)
        if container is None:
            raise SurfaceError("edge mode has no dedicated non-scrollable surface")
        if find_probe_scroll_container(xml_bytes) is not None:
            raise SurfaceError("edge mode exposes a package-owned scrollable container")
    else:
        container = find_probe_scroll_container(xml_bytes)
        if container is None:
            raise SurfaceError("owned probe has no native ScrollView geometry")
        if not bounds_intersect(container, safe_viewport):
            raise SurfaceError("owned probe ScrollView does not intersect its inset-safe frame")
    display_left, display_top, display_right, display_bottom = display_viewport
    safe_left, safe_top, safe_right, safe_bottom = safe_viewport
    if direction == "bottom" and safe_bottom != display_bottom:
        raise SurfaceError("bottom edge is outside the probe's inset-safe frame")
    if direction == "left" and safe_left != display_left:
        raise SurfaceError("left edge is outside the probe's inset-safe frame")
    if direction == "right" and safe_right != display_right:
        raise SurfaceError("right edge is outside the probe's inset-safe frame")

    obstacles = (
        _probe_edge_semantic_obstacles(xml_bytes, container, safe_viewport)
        if edge_mode else _probe_semantic_obstacles(xml_bytes, container, safe_viewport)
    )
    width = safe_right - safe_left
    height = safe_bottom - safe_top
    if width < 96 or height < 96:
        raise SurfaceError("owned probe safe frame is too small for an edge gesture")
    candidates: list[tuple[tuple[int, int], tuple[int, int]]] = []
    if direction == "bottom":
        distance = max(64, min(160, height // 3))
        y_start = safe_bottom - 2
        y_end = y_start - distance
        for x in (
            safe_left + 8, safe_left + 24,
            safe_left + width // 4, safe_left + width // 2,
            safe_left + (3 * width) // 4,
            safe_right - 24, safe_right - 8,
        ):
            if safe_left + 2 <= x <= safe_right - 2:
                candidates.append(((x, y_start), (x, y_end)))
    else:
        distance = max(64, min(200, width // 3))
        x_start = safe_left + 2 if direction == "left" else safe_right - 2
        x_end = x_start + distance if direction == "left" else x_start - distance
        for y in (
            safe_top + 8, safe_top + 24,
            safe_top + height // 4, safe_top + height // 2,
            safe_top + (3 * height) // 4,
            safe_bottom - 24, safe_bottom - 8,
        ):
            if safe_top + 2 <= y <= safe_bottom - 2:
                candidates.append(((x_start, y), (x_end, y)))
    for start, end in candidates:
        if any(_edge_segment_intersects(start, end, obstacle) for obstacle in obstacles):
            continue
        if edge_mode and _probe_scrollable_nodes_intersecting(xml_bytes, (start, end)):
            raise SurfaceError("edge gesture intersects a package-owned scrollable node")
        return EdgeNavigationSwipe(
            direction=direction,
            coordinates=(*start, *end, EDGE_NAVIGATION_DURATION_MS),
            display_viewport=display_viewport,
            safe_viewport=safe_viewport,
            scroll_container=container,
            obstacle_count=len(obstacles),
        )
    raise SurfaceError(
        f"owned probe exposes no semantic empty {direction} edge lane"
    )


def focused_package(window_dump: str) -> str | None:
    matches = list(WINDOW_FOCUS_RE.finditer(window_dump))
    if len(matches) != 1:
        return None
    body = matches[0].group("body").strip()
    parts = body.split(maxsplit=2)
    if len(parts) != 3:
        return None
    descriptor = parts[2]
    component = re.sub(r"^u\d+:", "", descriptor)
    if "/" in component:
        # Component-style focus remains the normal path for application
        # windows.  The semantic node check below binds the rendered XML to
        # this package; no title-to-package inference is needed here.
        return component.split("/", 1)[0] or None

    # Android 16 can expose a title-only focus such as
    # ``Window{... u0 NotificationShade}``.  A title is not an owner.  Resolve
    # it through the exact WindowManager block and its session package, and
    # reject the title if that complete attribution is unavailable.
    identity = f"Window{{{body}}}"
    return _title_window_package(window_dump, identity)


def focused_component(window_dump: str) -> str | None:
    """Return the exact current-focus component when WMS exposes one.

    Title-only windows such as ``NotificationShade`` intentionally return
    ``None`` here; their package can be resolved through the stricter session
    attribution used by :func:`focused_package`, but a title is not an
    Activity component.
    """
    matches = list(WINDOW_FOCUS_RE.finditer(window_dump))
    if len(matches) != 1:
        return None
    body = matches[0].group("body").strip()
    parts = body.split(maxsplit=2)
    if len(parts) != 3:
        return None
    descriptor = re.sub(r"^u\d+:", "", parts[2])
    return descriptor if "/" in descriptor else None


def _window_dump_blocks(window_dump: str) -> Iterable[tuple[str, str]]:
    """Yield exact top-level WindowManager window identities and their blocks."""
    lines = window_dump.splitlines()
    starts = [
        index for index, line in enumerate(lines)
        if re.match(r"^\s*Window\s+#\d+\s+Window\{", line)
    ]
    for position, start in enumerate(starts):
        end = starts[position + 1] if position + 1 < len(starts) else len(lines)
        header = lines[start].strip()
        match = re.match(r"^Window\s+#\d+\s+(Window\{[^}]+\})", header)
        if match is None:
            continue
        yield match.group(1), "\n".join(lines[start:end])


def _window_field_bool(block: str, expression: str) -> bool | None:
    match = re.search(expression + r"\s*=\s*(true|false)\b", block)
    return None if match is None else match.group(1) == "true"


def _window_field_int(block: str, expression: str) -> int | None:
    match = re.search(expression + r"\s*[:=]\s*(0x[0-9a-fA-F]+|\d+)\b", block)
    if match is None:
        return None
    try:
        return int(match.group(1), 0)
    except ValueError:
        return None


def _window_field_token(block: str, expression: str) -> str | None:
    match = re.search(expression + r"\s*[:=]\s*([^\s,}]+)", block)
    return None if match is None else match.group(1)


def navigation_window_state(window_dump: str) -> dict[str, Any]:
    """Parse the exact navigation-window evidence from a WMS dump.

    A hidden product can still retain ``ScreenDecorOverlay`` windows with
    ``ty=NAVIGATION_BAR_PANEL`` and no surface.  Those are recorded as hidden
    evidence rather than mistaken for a visible software navigation bar.  A
    window with an undocumented title or incomplete readiness fields is
    reported as ``unknown`` so a live run cannot silently pass it.
    """
    matches: list[dict[str, Any]] = []
    for identity, block in _window_dump_blocks(window_dump):
        body = identity[identity.find("{") + 1:-1]
        type_token = _window_field_token(block, r"\bty\b")
        normalized_type = type_token.casefold() if type_token else None
        title_match = re.search(
            r"(?:navigationbar|navigation_bar|nav_bar|gesturebar)", body,
            flags=re.IGNORECASE,
        )
        type_match = normalized_type in {
            "2019", "0x7df", "navigation_bar", "navigation_bar_panel",
        }
        if title_match is None and not type_match:
            continue
        has_surface = _window_field_bool(block, r"\bmHasSurface\b")
        ready = _window_field_bool(block, r"\bisReadyForDisplay\(\)")
        visible = _window_field_bool(block, r"\bisVisible\b")
        matches.append({
            "identity": identity,
            "type": type_token,
            "has_surface": has_surface,
            "ready_for_display": ready,
            "visible": visible,
            "present": (
                has_surface is True and ready is True and visible is True
            ) if None not in (has_surface, ready, visible) else None,
        })
    if not matches:
        return {
            "status": "absent", "known": True, "present": False,
            "windows": [],
            "interpretation": "no recognized navigation-bar window/type in full WMS dump",
        }
    if any(item["present"] is True for item in matches):
        status = "visible"
        present: bool | None = True
    elif any(item["present"] is None for item in matches):
        status = "unknown"
        present = None
    else:
        status = "hidden"
        present = False
    return {
        "status": status, "known": True, "present": present,
        "windows": matches,
        "interpretation": "recognized navigation-bar window/type readiness fields",
    }


def top_resumed_activity_snapshot(activity_dump: str) -> dict[str, Any]:
    """Return the bounded current top ActivityRecord identity for evidence."""
    record = _current_activity_record(activity_dump)
    if record is None:
        return {"component": None, "uid": None}
    component, _ = record
    return {"component": component, "uid": _activity_process_uid(record)}


def edge_navigation_swipe_is_allowlisted(args: Sequence[str], label: str) -> bool:
    """Validate only runner-derived bottom/left/right edge swipes."""
    if args[:3] != ["shell", "input", "swipe"] or len(args) != 8:
        return False
    direction = label.removeprefix("edge-navigation:")
    if direction not in EDGE_NAVIGATION_DIRECTIONS:
        return False
    try:
        x1, y1, x2, y2, duration = (int(value) for value in args[3:8])
    except (TypeError, ValueError):
        return False
    if min(x1, y1, x2, y2) < 0 or not 100 <= duration <= 1000:
        return False
    if direction == "bottom":
        return x1 == x2 and y1 > y2
    if direction == "left":
        return y1 == y2 and x2 > x1
    return y1 == y2 and x1 > x2


def _window_session_identity(block: str) -> str | None:
    match = re.search(r"\bmSession\s*[:=]\s*(Session\{[^}]+\})", block)
    return None if match is None else match.group(1)


def _window_package(block: str) -> str | None:
    # Match the top-level WindowState owner package.  Do not accidentally
    # accept mPackageName from a nested session or mOwnerPackageName from a
    # different diagnostic line.
    match = re.search(r"\bpackage\s*=\s*([^\s,}]+)", block)
    return None if match is None else match.group(1)


def _window_session_packages(window_dump: str) -> tuple[dict[str, str], frozenset[str]]:
    """Return exact WindowManager session->package bindings and ambiguities."""
    lines = window_dump.splitlines()
    starts = [
        index for index, line in enumerate(lines)
        if re.match(r"^\s*Session\s+(Session\{[^}]+\}):\s*$", line)
    ]
    packages: dict[str, str] = {}
    ambiguous: set[str] = set()
    for position, start in enumerate(starts):
        end = starts[position + 1] if position + 1 < len(starts) else len(lines)
        header = lines[start].strip()
        header_match = re.match(r"^Session\s+(Session\{[^}]+\}):\s*$", header)
        if header_match is None:
            continue
        session = header_match.group(1)
        values = re.findall(r"\bmPackageName\s*=\s*([^\s,}]+)",
                            "\n".join(lines[start:end]))
        unique = set(values)
        if len(unique) != 1:
            if values:
                ambiguous.add(session)
            continue
        package = values[0]
        if session in packages and packages[session] != package:
            ambiguous.add(session)
        else:
            packages[session] = package
    return packages, frozenset(ambiguous)


def _session_uid(session: str) -> int | None:
    # Current Android 16 dumps use Session{<token> <pid>:u<user>a<uid>}.
    # Keep this check optional for platform sessions that do not expose an
    # app UID in their textual identity; package/session binding remains the
    # required attribution.
    match = re.search(r"\bu\d+a(\d+)\b", session)
    if match is None:
        return None
    try:
        return int(match.group(1), 10)
    except ValueError:
        return None


def _title_window_package(window_dump: str, identity: str) -> str | None:
    """Resolve a title-only current-focus Window through exact ownership."""
    matches = [(candidate, block) for candidate, block in _window_dump_blocks(window_dump)
               if candidate == identity]
    if len(matches) != 1:
        return None
    _, block = matches[0]
    # A title-only current-focus line must point at a real visible native
    # surface.  Hidden or not-ready stale windows are not focus evidence.
    if any(_window_field_bool(block, expression) is not True for expression in (
        r"\bmHasSurface\b", r"\bisReadyForDisplay\(\)", r"\bisVisible\b",
    )):
        return None
    package = _window_package(block)
    session = _window_session_identity(block)
    owner_uid = _window_field_int(block, r"\bmOwnerUid\b")
    if package is None or session is None or owner_uid is None:
        return None
    session_packages, ambiguous = _window_session_packages(window_dump)
    session_package = session_packages.get(session)
    if session in ambiguous or session_package is None:
        return None
    if package.casefold() != session_package.casefold():
        return None
    session_uid = _session_uid(session)
    if session_uid is not None and session_uid != owner_uid:
        return None
    return package


def volume_overlay_acceptance(
    window_dump: str,
    *,
    allowed_focus_packages: Iterable[str] = VOLUME_FOCUS_PACKAGES,
) -> VolumeOverlayMatch:
    """Validate the native non-focusable VolumeDialog ownership contract.

    ``mCurrentFocus`` deliberately names the underlying guest window.  The
    overlay itself is accepted only when the exact ``VolumeDialog`` window is
    visible, ready, and backed by a surface.  Its owner package and session
    must resolve to the same SystemUI package.  The owner UID is checked
    against the UID encoded in the session when the latter is available; the
    parser never assumes the platform's UID 1000 because Android builds can
    assign SystemUI a different application UID.  AOSP may print the window
    type as either the symbolic ``VOLUME_OVERLAY`` name or its numeric value.
    """
    current = focused_package(window_dump)
    allowed = {value.casefold() for value in allowed_focus_packages}
    if current is None or current.casefold() not in allowed:
        raise SurfaceError(
            "volume overlay underlying focus is not an accepted guest package: "
            f"observed={current!r}"
        )

    candidates: list[tuple[str, str]] = []
    for identity, block in _window_dump_blocks(window_dump):
        # Match the window title as a token.  A generic label in UiAutomator
        # or an unrelated SystemUI window is not ownership evidence.
        body = identity[identity.find("{") + 1:-1]
        if re.search(r"(?:^|\s)VolumeDialog(?:\s|$)", body):
            candidates.append((identity, block))
    if not candidates:
        raise SurfaceError("exact VolumeDialog window is not present")
    if len(candidates) != 1:
        raise SurfaceError("multiple VolumeDialog windows make ownership ambiguous")

    identity, block = candidates[0]
    has_surface = _window_field_bool(block, r"\bmHasSurface\b")
    ready = _window_field_bool(block, r"\bisReadyForDisplay\(\)")
    visible = _window_field_bool(block, r"\bisVisible\b")
    if has_surface is not True:
        raise SurfaceError(f"VolumeDialog surface is not ready: mHasSurface={has_surface!r}")
    if ready is not True:
        raise SurfaceError(f"VolumeDialog is not ready for display: {ready!r}")
    if visible is not True:
        raise SurfaceError(f"VolumeDialog is not visible: {visible!r}")

    type_token = _window_field_token(block, r"\b(?:ty|type)\b")
    if type_token is None:
        raise SurfaceError("VolumeDialog window type is unavailable")
    type_value: int | None = None
    type_name: str | None = None
    if type_token.casefold() == VOLUME_OVERLAY_TYPE_NAME.casefold():
        type_name = VOLUME_OVERLAY_TYPE_NAME
    else:
        try:
            type_value = int(type_token, 0)
        except ValueError:
            type_value = None
        if type_value != VOLUME_OVERLAY_TYPE:
            raise SurfaceError(
                f"VolumeDialog has an unexpected window type: observed={type_token!r} "
                f"expected={VOLUME_OVERLAY_TYPE_NAME} or {VOLUME_OVERLAY_TYPE}"
            )

    owner_uid = _window_field_int(block, r"\bmOwnerUid\b")
    if owner_uid is None:
        raise SurfaceError("VolumeDialog owner UID is unavailable")
    owner_package = _window_package(block)
    if owner_package is None:
        raise SurfaceError("VolumeDialog owner package is unavailable")
    owner_session = _window_session_identity(block)
    if owner_session is None:
        raise SurfaceError("VolumeDialog owner session is unavailable")
    session_packages, ambiguous_sessions = _window_session_packages(window_dump)
    owner_session_package = session_packages.get(owner_session)
    if owner_session in ambiguous_sessions or owner_session_package is None:
        raise SurfaceError(
            "VolumeDialog owner session has no unique package attribution: "
            f"session={owner_session!r}"
        )
    if owner_package.casefold() not in {value.casefold() for value in SYSTEM_UI_PACKAGES}:
        raise SurfaceError(
            "VolumeDialog owner package is not SystemUI: "
            f"observed={owner_package!r}"
        )
    if owner_session_package.casefold() != owner_package.casefold():
        raise SurfaceError(
            "VolumeDialog owner package does not match its WindowManager session: "
            f"window={owner_package!r} session={owner_session_package!r}"
        )
    session_uid = _session_uid(owner_session)
    if session_uid is not None and session_uid != owner_uid:
        raise SurfaceError(
            "VolumeDialog owner UID does not match its WindowManager session: "
            f"window={owner_uid} session={session_uid}"
        )

    return VolumeOverlayMatch(
        identity=identity,
        focused_package=current,
        has_surface=has_surface,
        ready_for_display=ready,
        visible=visible,
        type_value=type_value,
        owner_uid=owner_uid,
        owner_package=owner_package,
        type_name=type_name,
        owner_session=owner_session,
        owner_session_package=owner_session_package,
    )


def _current_activity_record(activity_dump: str) -> tuple[str, list[str]] | None:
    """Return only the current top ActivityRecord and its bounded record text.

    `intent.pkg` is deliberately ignored.  For a runtime permission request it
    names the resolved PermissionController activity, not the app whose UID
    owns the request.  The ActivityRecord's launched-from fields are the
    caller binding that the activity manager exposes for this purpose.
    """
    lines = activity_dump.splitlines()
    top_index = None
    top_component = None
    top_record = None
    top_markers = ("mResumedActivity", "topResumedActivity", "mFocusedApp")
    for index, line in enumerate(lines):
        if not any(marker.casefold() in line.casefold() for marker in top_markers):
            continue
        component_match = re.search(
            r"\b(?P<user>u\d+)\s+(?P<component>[A-Za-z0-9_.]+/[A-Za-z0-9_.$]+)",
            line,
        )
        record_match = re.search(r"ActivityRecord\{(?P<record>[^}]+)\}", line)
        if component_match is None or record_match is None:
            continue
        top_index = index
        top_component = component_match.group("component")
        top_record = record_match.group("record").split()[0]
        break
    if top_index is None or top_component is None or top_record is None:
        return None
    record_starts = [
        index for index, line in enumerate(lines)
        if (record_match := re.search(r"ActivityRecord\{(?P<record>[^}]+)\}", line))
        and record_match.group("record").split()[0] == top_record
        and index >= top_index
    ]
    # The top-resume summary and the detailed Hist/Task record are often
    # separate sections.  Match the exact ActivityRecord identity, then keep
    # each bounded record block separate so a neighbouring historical caller
    # cannot satisfy the current record's ownership check.
    fallback_block: list[str] | None = None
    for start in record_starts:
        block = [lines[start]]
        for line in lines[start + 1:start + 96]:
            record_match = re.search(r"ActivityRecord\{(?P<record>[^}]+)\}", line)
            if record_match and record_match.group("record").split()[0] != top_record:
                break
            block.append(line)
        if fallback_block is None:
            fallback_block = block
        block_text = "\n".join(block)
        if re.search(r"\blaunchedFromUid\s*[:=]", block_text) or re.search(
            r"\blaunchedFromPackage\s*[:=]", block_text
        ):
            return top_component, block
    return top_component, fallback_block or [lines[top_index]]


def _normalized_component(component: str) -> str:
    package, separator, activity = component.partition("/")
    if not separator:
        return component
    if activity.startswith("."):
        activity = package + activity
    return f"{package}/{activity}"


def _activity_process_uid(record: tuple[str, list[str]]) -> int | None:
    """Read the UID of the exact current ActivityRecord's ProcessRecord."""
    _, lines = record
    block = "\n".join(lines)
    values = re.findall(r"\bapp=ProcessRecord\{[^\n]*?/u(\d+)a(\d+)\b", block)
    if len(values) != 1:
        return None
    user_id, app_id = (int(value) for value in values[0])
    # ActivityManager prints an appId after the ``a`` marker (for example
    # ``u0a152``), while pm list packages -U exposes the full per-user UID
    # (10152).  Convert using UserHandle's per-user range without accepting a
    # bare process number as ownership evidence.
    full_app_id = app_id if app_id >= 10000 else 10000 + app_id
    return user_id * 100000 + full_app_id


def probe_main_activity_identity(
    window_dump: str, activity_dump: str, expected_uid: int | None,
) -> None:
    """Fence the probe's focused MainActivity to its installed package UID."""
    if expected_uid is None:
        raise SurfaceError("owned probe UID is unavailable for MainActivity readiness")
    focus = focused_component(window_dump)
    if focus is None or _normalized_component(focus) != _normalized_component(ACTIVITY):
        raise SurfaceError(f"focused component is not the owned probe MainActivity: {focus!r}")
    record = _current_activity_record(activity_dump)
    if record is None:
        raise SurfaceError("current ActivityRecord is unavailable for the owned probe")
    component, _ = record
    if _normalized_component(component) != _normalized_component(ACTIVITY):
        raise SurfaceError(f"current ActivityRecord is not the owned probe MainActivity: {component!r}")
    process_uid = _activity_process_uid(record)
    if process_uid != expected_uid:
        raise SurfaceError(
            f"owned probe MainActivity UID does not match installed package: "
            f"observed={process_uid!r} expected={expected_uid!r}"
        )


def probe_main_activity_acceptance(
    window_dump: str, activity_dump: str, xml_bytes: bytes, expected_uid: int | None,
) -> SemanticMatch:
    """Bind probe readiness to its focused MainActivity and installed UID.

    The probe's large-font ScrollView can legitimately leave its headline off
    screen.  A fresh visible known action anchor is therefore sufficient, but
    a background package, a stale headline, or a different UID is not.  The
    caller may use :func:`probe_main_activity_identity` for the bounded native
    ScrollView recovery path when every action is initially below the viewport.
    """
    probe_main_activity_identity(window_dump, activity_dump, expected_uid)
    viewport = probe_content_viewport(xml_bytes, window_dump)
    if viewport is None:
        raise SurfaceError("owned probe hierarchy has no inset-safe content viewport")
    match = find_visible_semantic_node(
        xml_bytes, packages={PACKAGE}, labels=PROBE_CONTROL_LABELS,
        require_clickable=True, viewport=viewport,
    )
    if match is None:
        raise SurfaceError("owned probe MainActivity has no visible known anchor")
    return match


def recents_surface_acceptance(
    window_dump: str, activity_dump: str, xml_bytes: bytes,
) -> RecentsSurfaceMatch:
    """Accept the native Quickstep RecentsActivity surface.

    Generic launcher labels are not stable on this build.  The exact current
    activity plus the native overview, task, and Screenshot action anchors are
    the bounded semantic contract observed in the Android 16 guest.
    """
    focus = focused_component(window_dump)
    expected_component = f"{RECENTS_PACKAGE}/{RECENTS_ACTIVITY}"
    if focus is None or _normalized_component(focus) != expected_component:
        raise SurfaceError(f"focused component is not Quickstep RecentsActivity: {focus!r}")
    record = _current_activity_record(activity_dump)
    if record is None or _normalized_component(record[0]) != expected_component:
        observed = record[0] if record is not None else None
        raise SurfaceError(f"current activity is not Quickstep RecentsActivity: {observed!r}")

    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        raise SurfaceError("Recents hierarchy has no producer viewport")
    nodes = list(xml_nodes(xml_bytes))
    package = RECENTS_PACKAGE.casefold()

    def visible_resource(resource_id: str) -> list[tuple[ET.Element, tuple[int, int, int, int]]]:
        found: list[tuple[ET.Element, tuple[int, int, int, int]]] = []
        for node in nodes:
            if node.attrib.get("package", "").casefold() != package:
                continue
            if _resource_id(node) != resource_id:
                continue
            bounds = parse_bounds(node.attrib.get("bounds", ""))
            if bounds is None or not node_visible(node, require_clickable=False, viewport=viewport):
                continue
            found.append((node, bounds))
        return found

    overview = visible_resource(RECENTS_OVERVIEW_RESOURCE_ID)
    if len(overview) != 1:
        raise SurfaceError(f"native Recents overview_panel is missing or ambiguous: {len(overview)}")
    overview_node, overview_bounds = overview[0]
    tasks = [
        (node, bounds) for node, bounds in visible_resource(RECENTS_TASK_RESOURCE_ID)
        if bounds_fully_contained(bounds, overview_bounds)
    ]
    if not tasks:
        raise SurfaceError("native Recents overview has no visible contained task_view_single")
    screenshots = [
        (node, bounds) for node, bounds in visible_resource(RECENTS_SCREENSHOT_RESOURCE_ID)
        if node.attrib.get("clickable", "false").casefold() == "true"
        and node.attrib.get("enabled", "true").casefold() != "false"
        and node_label(node).casefold().find("screenshot") >= 0
    ]
    if len(screenshots) != 1:
        raise SurfaceError(
            f"native Recents Screenshot action is missing or ambiguous: {len(screenshots)}"
        )
    screenshot_node, screenshot_bounds = screenshots[0]
    semantic = SemanticMatch(
        package=screenshot_node.attrib.get("package", RECENTS_PACKAGE),
        label=node_label(screenshot_node), bounds=screenshot_bounds,
        clickable=True, enabled=True,
    )
    return RecentsSurfaceMatch(
        focused_component=expected_component,
        overview_bounds=overview_bounds,
        task_bounds=tasks[0][1],
        screenshot=semantic,
    )


def recents_anchor_counts(xml_bytes: bytes) -> dict[str, int]:
    """Count native Recents anchors in one parsed hierarchy.

    This is diagnostic metadata only.  Readiness continues to use
    :func:`recents_surface_acceptance`, including its exact focus, activity,
    package, viewport, containment, and enabled-action checks.
    """
    counts = {
        RECENTS_OVERVIEW_RESOURCE_ID: 0,
        RECENTS_TASK_RESOURCE_ID: 0,
        RECENTS_SCREENSHOT_RESOURCE_ID: 0,
    }
    root = xml_root(xml_bytes)
    for node in root.iter():
        if node.attrib.get("package", "").casefold() != RECENTS_PACKAGE.casefold():
            continue
        resource_id = _resource_id(node)
        if resource_id in counts:
            counts[resource_id] += 1
    return counts


def xml_packages(xml_bytes: bytes) -> list[str]:
    """Return the distinct package names emitted in one UI hierarchy."""
    root = xml_root(xml_bytes)
    return sorted({
        node.attrib["package"]
        for node in root.iter()
        if node.attrib.get("package")
    })


def permission_dialog_attributed_to_probe(activity_dump: str,
                                          expected_uid: int | None = None) -> bool:
    """Bind the *current* GrantPermissionsActivity to this installed probe.

    A permission-controller window or a nearby historical activity is not an
    ownership proof.  The current top record must be the native
    `GrantPermissionsActivity`, and its activity-manager caller fields must
    name both this package and the UID observed after installation.
    """
    if expected_uid is None:
        return False
    record = _current_activity_record(activity_dump)
    if record is None:
        return False
    component, lines = record
    package, activity = component.split("/", 1)
    if package.casefold() not in {item.casefold() for item in PERMISSION_PACKAGES}:
        return False
    if "GrantPermissionsActivity" not in activity:
        return False
    block = "\n".join(lines)
    uid_match = re.search(r"\blaunchedFromUid\s*[:=]\s*(\d+)\b", block)
    package_match = re.search(
        r"\blaunchedFromPackage\s*[:=]\s*([^\s,}]+)", block,
    )
    return (
        uid_match is not None and int(uid_match.group(1)) == expected_uid
        and package_match is not None
        and package_match.group(1).strip().casefold() == PACKAGE.casefold()
    )


def permission_dialog_has_probe_label(xml_bytes: bytes) -> bool:
    viewport = xml_viewport(xml_bytes)
    return find_visible_semantic_node(
        xml_bytes, packages=PERMISSION_PACKAGES, labels=(PROBE_LABEL,),
        viewport=viewport,
    ) is not None


def permission_dialog_surface_match(
    xml_bytes: bytes, *, density: int | None = None,
) -> SemanticMatch:
    """Return a native permission-dialog anchor before or after scrolling.

    At high density the action buttons can start below the UiAutomator
    viewport.  The attributed dialog is still a real surface when its native
    grant ScrollView and owned permission message are visible; the bounded
    input path later scrolls to an enabled action before tapping it.  When a
    density is supplied, an action is accepted only after its visible bounds
    meet the native 48dp target.  Without a fenced density, the function
    deliberately falls back to the message anchor rather than accepting an
    unverified clipped action.
    """
    viewport = xml_viewport(xml_bytes)
    action = (
        find_visible_permission_action(
            xml_bytes, labels=tuple(PERMISSION_ACTIONS), density=density,
        )
        if density is not None else None
    )
    if action is not None:
        return action
    container = find_permission_scroll_container(xml_bytes)
    if container is None:
        raise SurfaceError("PermissionController grant ScrollView is not visible")
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() not in {
            item.casefold() for item in PERMISSION_PACKAGES
        }:
            continue
        if _resource_id(node) != "permission_message":
            continue
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not node_visible(node, require_clickable=False, viewport=viewport):
            continue
        if not bounds_intersect(bounds, container) or not label_matches(node_label(node), (PROBE_LABEL,)):
            continue
        return SemanticMatch(
            package=node.attrib.get("package", ""), label=node_label(node),
            bounds=bounds, clickable=False,
            enabled=node.attrib.get("enabled", "true").casefold() != "false",
        )
    raise SurfaceError("attributed permission dialog has no visible owned message anchor")


def notification_empty_evidence(xml_bytes: bytes) -> bool:
    """Prove that SystemUI's notification stack has no visible rows.

    The semantic anchor is the real AOSP `notification_stack_scroller`; an
    arbitrary SystemUI label or a focused shade window is not enough.  Rows
    with zero bounds are producer-hidden and do not count as visible cards.
    """
    viewport = xml_viewport(xml_bytes)
    stack_present = False
    visible_rows = 0
    system_ui_packages = {value.casefold() for value in SYSTEM_UI_PACKAGES}
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() not in system_ui_packages:
            continue
        resource_id = node.attrib.get("resource-id", "").rsplit("/", 1)[-1]
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if resource_id == NOTIFICATION_STACK_RESOURCE_ID:
            if node_visible(node, require_clickable=False, viewport=viewport):
                stack_present = True
        elif resource_id == NOTIFICATION_ROW_RESOURCE_ID:
            if node_visible(node, require_clickable=False, viewport=viewport):
                visible_rows += 1
    return stack_present and visible_rows == 0


def notification_stack_acceptance(
    window_dump: str, xml_bytes: bytes,
) -> NotificationStackMatch:
    """Accept the native expanded notification stack with or without rows.

    The stack itself is the stable AOSP ownership anchor.  Existing system
    notifications (for example the Root and serial-console rows on the
    managed guest) are valid content and must not be mistaken for a failed
    surface.  The separate empty-state check below is conditional on the
    baseline notification inventory being empty.
    """
    current = focused_package(window_dump)
    allowed = {item.casefold() for item in SYSTEM_UI_PACKAGES}
    if current is None or current.casefold() not in allowed:
        raise SurfaceError(
            "notification shade is not owned by SystemUI: "
            f"observed focused package={current!r}"
        )
    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        raise SurfaceError("notification hierarchy has no producer viewport")
    system_ui_packages = allowed
    stacks: list[tuple[int, int, int, int]] = []
    rows: list[tuple[int, int, int, int]] = []
    for node in xml_nodes(xml_bytes):
        if node.attrib.get("package", "").casefold() not in system_ui_packages:
            continue
        resource_id = _resource_id(node)
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None or not node_visible(
            node, require_clickable=False, viewport=viewport,
        ):
            continue
        if resource_id == NOTIFICATION_STACK_RESOURCE_ID:
            stacks.append(bounds)
        elif resource_id == NOTIFICATION_ROW_RESOURCE_ID:
            rows.append(bounds)
    if len(stacks) != 1:
        raise SurfaceError(
            "native notification stack anchor is missing or ambiguous: "
            f"{len(stacks)} visible anchors"
        )
    stack = stacks[0]
    contained_rows = tuple(bounds for bounds in rows if bounds_fully_contained(bounds, stack))
    if len(contained_rows) != len(rows):
        raise SurfaceError("a visible notification row escaped the native stack bounds")
    return NotificationStackMatch(
        focused_package=current, stack_bounds=stack,
        visible_row_bounds=contained_rows,
    )


def power_global_actions_acceptance(
    window_dump: str, xml_bytes: bytes, *, density: int,
) -> PowerGlobalActionsMatch:
    """Accept a real Global Actions action through its native parent target.

    Android's Global Actions hierarchy exposes the action text as a
    non-clickable ``android:id/message`` TextView.  The action itself is the
    nearest clickable LinearLayout ancestor.  This branch is deliberately
    separate from :func:`semantic_acceptance`: changing the generic
    clickable rule would make unrelated label nodes appear actionable.
    """
    minimum_px = permission_action_min_px(density)
    current = focused_package(window_dump)
    if current is None or current.casefold() != "com.android.systemui":
        raise SurfaceError(
            "Global Actions focused owner is not com.android.systemui: "
            f"observed={current!r}"
        )

    focus_matches = list(WINDOW_FOCUS_RE.finditer(window_dump))
    if len(focus_matches) != 1:
        raise SurfaceError("Global Actions current focus is missing or ambiguous")
    focus_body = focus_matches[0].group("body").strip()
    focus_parts = focus_body.split(maxsplit=2)
    if len(focus_parts) != 3:
        raise SurfaceError("Global Actions current focus has an invalid Window identity")
    focused_window_name = re.sub(r"^u\d+:", "", focus_parts[2])
    if focused_window_name != POWER_GLOBAL_ACTIONS_WINDOW_NAME:
        raise SurfaceError(
            "Global Actions current focus is not GlobalActionsDialogLite: "
            f"observed={focused_window_name!r}"
        )
    focused_window = f"Window{{{focus_body}}}"

    matching_windows = [
        (identity, block) for identity, block in _window_dump_blocks(window_dump)
        if identity == focused_window
    ]
    if len(matching_windows) != 1:
        raise SurfaceError(
            "GlobalActionsDialogLite WindowManager identity is missing or ambiguous"
        )
    _identity, block = matching_windows[0]
    for expression, description in (
        (r"\bmHasSurface\b", "surface"),
        (r"\bisReadyForDisplay\(\)", "ready-for-display"),
        (r"\bisVisible\b", "visibility"),
    ):
        if _window_field_bool(block, expression) is not True:
            raise SurfaceError(
                f"GlobalActionsDialogLite {description} evidence is not true"
            )
    owner_package = _window_package(block)
    if owner_package is None or owner_package.casefold() != "com.android.systemui":
        raise SurfaceError(
            "GlobalActionsDialogLite owner package is not SystemUI: "
            f"observed={owner_package!r}"
        )
    owner_uid = _window_field_int(block, r"\bmOwnerUid\b")
    if owner_uid is None:
        raise SurfaceError("GlobalActionsDialogLite owner UID is unavailable")
    owner_session = _window_session_identity(block)
    if owner_session is None:
        raise SurfaceError("GlobalActionsDialogLite owner session is unavailable")
    session_packages, ambiguous_sessions = _window_session_packages(window_dump)
    owner_session_package = session_packages.get(owner_session)
    if owner_session in ambiguous_sessions or owner_session_package is None:
        raise SurfaceError(
            "GlobalActionsDialogLite owner session has no unique package attribution"
        )
    if owner_session_package.casefold() != owner_package.casefold():
        raise SurfaceError(
            "GlobalActionsDialogLite owner package does not match its WindowManager session"
        )
    session_uid = _session_uid(owner_session)
    if session_uid is None or session_uid != owner_uid:
        raise SurfaceError(
            "GlobalActionsDialogLite owner UID does not match its WindowManager session"
        )

    viewport = xml_viewport(xml_bytes)
    if viewport is None:
        raise SurfaceError("Global Actions hierarchy has no producer viewport")
    system_ui = "com.android.systemui"
    nodes = list(xml_nodes(xml_bytes))
    roots = [
        node for node in nodes
        if node.attrib.get("package", "").casefold() == system_ui
        and node.attrib.get("resource-id", "") == POWER_GLOBAL_ACTIONS_ROOT_RESOURCE_ID
    ]
    if len(roots) != 1:
        raise SurfaceError(
            "Global Actions native root is missing or ambiguous: "
            f"{len(roots)} exact {POWER_GLOBAL_ACTIONS_ROOT_RESOURCE_ID!r} nodes"
        )
    root_node = roots[0]
    root_bounds = parse_bounds(root_node.attrib.get("bounds", ""))
    if root_bounds is None or not node_visible(
        root_node, require_clickable=False, viewport=viewport
    ):
        raise SurfaceError("Global Actions native root is not visible inside the producer viewport")
    if not bounds_fully_contained(root_bounds, viewport):
        raise SurfaceError("Global Actions native root escaped the producer viewport")

    parent_by_id = {
        id(child): parent
        for parent in nodes
        for child in list(parent)
    }
    allowed_labels = {item.casefold(): item for item in POWER_GLOBAL_ACTION_LABELS}
    candidates: list[PowerGlobalActionsMatch] = []
    for label_node in nodes:
        if label_node.attrib.get("package", "").casefold() != system_ui:
            continue
        if label_node.attrib.get("resource-id", "") != POWER_GLOBAL_ACTIONS_LABEL_RESOURCE_ID:
            continue
        label_values = tuple(
            value.strip() for value in (
                label_node.attrib.get("text", ""),
                label_node.attrib.get("content-desc", ""),
            ) if value.strip()
        )
        label = next(
            (allowed_labels[value.casefold()] for value in label_values
             if value.casefold() in allowed_labels),
            None,
        )
        if label is None:
            continue
        label_bounds = parse_bounds(label_node.attrib.get("bounds", ""))
        if label_bounds is None or not node_visible(
            label_node, require_clickable=False, viewport=viewport
        ):
            continue
        if not bounds_fully_contained(label_bounds, root_bounds):
            continue

        ancestors: list[ET.Element] = []
        ancestor = parent_by_id.get(id(label_node))
        while ancestor is not None:
            ancestors.append(ancestor)
            if ancestor is root_node:
                break
            ancestor = parent_by_id.get(id(ancestor))
        if not ancestors or ancestors[-1] is not root_node:
            continue

        action_node: ET.Element | None = None
        for ancestor in ancestors:
            # The root's own clickable flag is a container property, not an
            # action target.  An action ancestor with identical root geometry
            # is rejected for the same oversized-root-as-button reason.
            if ancestor is root_node:
                break
            if ancestor.attrib.get("package", "").casefold() != system_ui:
                continue
            action_bounds = parse_bounds(ancestor.attrib.get("bounds", ""))
            if action_bounds is None or action_bounds == root_bounds:
                continue
            if not node_visible(ancestor, require_clickable=True, viewport=viewport):
                continue
            if not bounds_fully_contained(action_bounds, root_bounds):
                continue
            width = action_bounds[2] - action_bounds[0]
            height = action_bounds[3] - action_bounds[1]
            if width < minimum_px or height < minimum_px:
                continue
            action_node = ancestor
            break
        if action_node is None:
            continue
        action_bounds = parse_bounds(action_node.attrib["bounds"])
        assert action_bounds is not None
        candidates.append(PowerGlobalActionsMatch(
            package=label_node.attrib.get("package", ""),
            label=label,
            bounds=action_bounds,
            clickable=True,
            enabled=action_node.attrib.get("enabled", "true").casefold() != "false",
            label_bounds=label_bounds,
            label_resource_id=POWER_GLOBAL_ACTIONS_LABEL_RESOURCE_ID,
            root_resource_id=POWER_GLOBAL_ACTIONS_ROOT_RESOURCE_ID,
            root_bounds=root_bounds,
            viewport=viewport,
            owner_package=owner_package,
            owner_uid=owner_uid,
            owner_session=owner_session,
            focused_window=focused_window,
            minimum_target_px=minimum_px,
        ))

    if not candidates:
        raise SurfaceError(
            "Global Actions has no visible enabled label with a distinct "
            "same-owner clickable ancestor inside global_actions_view"
        )
    # Prefer a deterministic primary action while allowing platform builds to
    # omit one of the optional emergency/lockdown actions.
    order = {label.casefold(): index for index, label in enumerate(POWER_GLOBAL_ACTION_LABELS)}
    candidates.sort(key=lambda match: order.get(match.label.casefold(), len(order)))
    return candidates[0]


def notification_inventory(notification_dump: str) -> dict[str, Any]:
    """Classify the pre-run active notification inventory without clearing it.

    Only record identity fields are retained.  Notification text and other
    user content are intentionally excluded from the report.  ``unknown`` is
    fail-closed: an unrecognised or failed dump cannot authorize an empty
    notification-state claim.
    """
    text = notification_dump.strip()
    if not text:
        return {"status": "unknown", "record_count": None, "records": []}
    record_markers = re.compile(
        r"(?:NotificationRecord\b|StatusBarNotification\s*\(|sbn\s*=\s*StatusBarNotification\s*\()",
        flags=re.IGNORECASE,
    )
    lines = text.splitlines()
    records: list[dict[str, str | None]] = []
    for index, line in enumerate(lines):
        if not record_markers.search(line):
            continue
        block = "\n".join(lines[index:index + 24])
        package_match = re.search(
            r"\b(?:pkg|package)\s*[=:]\s*([A-Za-z0-9_.]+)", block,
            flags=re.IGNORECASE,
        )
        id_match = re.search(
            r"\b(?:id|notificationid)\s*[=:]\s*(-?\d+)", block,
            flags=re.IGNORECASE,
        )
        channel_match = re.search(
            r"\b(?:channelId|channel)\s*[=:]\s*([A-Za-z0-9_.-]+)", block,
            flags=re.IGNORECASE,
        )
        records.append({
            "package": package_match.group(1) if package_match else None,
            "id": id_match.group(1) if id_match else None,
            "channel": channel_match.group(1) if channel_match else None,
        })
    if records:
        return {
            "status": "nonempty", "record_count": len(records), "records": records,
        }
    if re.search(
        r"(?:no\s+active\s+records|no\s+notifications|active\s+notifications\s*[:=]\s*0)",
        text, flags=re.IGNORECASE,
    ):
        return {"status": "empty", "record_count": 0, "records": []}
    return {"status": "unknown", "record_count": None, "records": []}


def notification_surface_evidence(xml_bytes: bytes, labels: Sequence[str]) -> bool:
    """Require a visible notification stack row containing the probe label."""
    viewport = xml_viewport(xml_bytes)
    stack_bounds: tuple[int, int, int, int] | None = None
    row_bounds: list[tuple[int, int, int, int]] = []
    system_ui_packages = {value.casefold() for value in SYSTEM_UI_PACKAGES}
    nodes = list(xml_nodes(xml_bytes))
    for node in nodes:
        if node.attrib.get("package", "").casefold() not in system_ui_packages:
            continue
        resource_id = node.attrib.get("resource-id", "").rsplit("/", 1)[-1]
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if bounds is None:
            continue
        if resource_id == NOTIFICATION_STACK_RESOURCE_ID and node_visible(
            node, require_clickable=False, viewport=viewport
        ):
            stack_bounds = bounds
        elif resource_id == NOTIFICATION_ROW_RESOURCE_ID and node_visible(
            node, require_clickable=False, viewport=viewport
        ):
            row_bounds.append(bounds)
    if stack_bounds is None or not row_bounds:
        return False
    for node in nodes:
        if node.attrib.get("package", "").casefold() not in system_ui_packages:
            continue
        label = node_label(node)
        bounds = parse_bounds(node.attrib.get("bounds", ""))
        if (
            label and bounds is not None and label_matches(label, labels)
            and node_visible(node, require_clickable=False, viewport=viewport)
            and bounds_fully_contained(bounds, stack_bounds)
            and any(bounds_fully_contained(bounds, row) for row in row_bounds)
        ):
            return True
    return False


def owned_notification_state_clean(notification_dump: str) -> bool:
    # Inspect only records that are explicitly owned by this package.  Root's
    # watcher may have an overlapping numeric ID; a global ID search would
    # incorrectly claim that Root state was ours and could invite unsafe
    # cleanup conclusions.
    lines = notification_dump.splitlines()
    for index, line in enumerate(lines):
        if not re.search(rf"(?:^|[\s(])(?:pkg|package)\s*[=:]\s*{re.escape(PACKAGE)}(?:\s|$|[,)])",
                         line, flags=re.IGNORECASE):
            continue
        block = "\n".join(lines[max(0, index - 16):index + 48]).casefold()
        if NOTIFICATION_CHANNEL.casefold() in block:
            return False
        if any(re.search(rf"(?:^|\s)(?:id|notificationid|key)\s*[=:]?[^\n]*\b{re.escape(notification_id)}\b",
                         block, flags=re.IGNORECASE) for notification_id in NOTIFICATION_IDS):
            return False
        # A record with our package marker is itself owned residue, even when
        # a framework build omits the numeric ID from dumpsys output.
        return False
    return True


def owned_notification_present(notification_dump: str, *, notification_id: str) -> bool:
    """Prove that the requested notification belongs to this probe.

    A visible SystemUI node with the probe's title is insufficient: the title
    can remain in a stale hierarchy after the app has posted nothing, and a
    different app can use the same words.  Bind the surface to the exact
    package, channel, and notification ID emitted by ``SystemUIProbe``.
    """
    if notification_id not in NOTIFICATION_IDS:
        raise ValueError(f"unsupported probe notification ID: {notification_id}")
    package_marker = re.compile(
        rf"(?:^|[\s(])(?:pkg|package)\s*[=:]\s*{re.escape(PACKAGE)}(?:\s|$|[,)])",
        flags=re.IGNORECASE,
    )
    identity_marker = re.compile(
        rf"(?:^|[\s(])(?:id|notificationid)\s*[=:]\s*{re.escape(notification_id)}\b",
        flags=re.IGNORECASE,
    )
    lines = notification_dump.splitlines()
    for index, line in enumerate(lines):
        if not package_marker.search(line):
            continue
        block = "\n".join(lines[max(0, index - 12):index + 64])
        if NOTIFICATION_CHANNEL.casefold() not in block.casefold():
            continue
        if identity_marker.search(block):
            return True
    return False


def owned_media_session_clean(media_dump: str) -> bool:
    folded = media_dump.casefold()
    return PACKAGE.casefold() not in folded and MEDIA_SESSION_TAG.casefold() not in folded


def owned_media_session_present(media_dump: str) -> bool:
    """Require both the probe package and its exact MediaSession tag."""
    folded = media_dump.casefold()
    return PACKAGE.casefold() in folded and MEDIA_SESSION_TAG.casefold() in folded


def semantic_acceptance(window_dump: str, xml_bytes: bytes, spec: SurfaceSpec) -> SemanticMatch:
    current = focused_package(window_dump)
    if current is None or current.casefold() not in {item.casefold() for item in spec.focus_packages}:
        raise SurfaceError(f"focused window package is not accepted: observed={current!r}")
    match = find_visible_semantic_node(
        xml_bytes, packages=spec.node_packages, labels=spec.labels,
        require_clickable=spec.clickable, viewport=xml_viewport(xml_bytes),
    )
    if match is None:
        raise SurfaceError(f"no visible enabled semantic node for labels={spec.labels}")
    current_folded = current.casefold()
    node_folded = match.package.casefold()
    mappings = {(focus.casefold(), node.casefold()) for focus, node in spec.node_focus_mappings}
    if node_folded != current_folded and (current_folded, node_folded) not in mappings:
        raise SurfaceError(
            f"semantic node package does not match focused package: focus={current!r} node={match.package!r}"
        )
    return match


def validate_png(data: bytes) -> None:
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise SurfaceError("screencap did not return a PNG signature")
    offset, saw_ihdr, saw_iend = 8, False, False
    while offset + 12 <= len(data):
        size = int.from_bytes(data[offset:offset + 4], "big")
        kind = data[offset + 4:offset + 8]
        end = offset + 12 + size
        if end > len(data):
            raise SurfaceError("PNG chunk exceeds returned data")
        payload = data[offset + 8:offset + 8 + size]
        expected_crc = int.from_bytes(data[offset + 8 + size:end], "big")
        if zlib.crc32(kind + payload) & 0xFFFFFFFF != expected_crc:
            raise SurfaceError("PNG chunk CRC is invalid")
        if kind == b"IHDR":
            if size != 13:
                raise SurfaceError("PNG IHDR has an invalid size")
            saw_ihdr = True
        if kind == b"IEND":
            if size != 0 or end != len(data):
                raise SurfaceError("PNG IEND is not the final chunk")
            saw_iend = True
            break
        offset = end
    if not saw_ihdr or not saw_iend:
        raise SurfaceError("PNG is incomplete")


def load_artifact_receipt(path: Path) -> dict[str, Any]:
    path = path.expanduser().resolve(strict=True)
    try:
        receipt = json.loads(path.read_text(encoding="utf-8"))
        artifact = receipt["artifact"]
        artifact_path = Path(artifact["path"]).expanduser().resolve(strict=True)
        expected_hash = str(artifact["sha256"]).lower()
        package, activity = str(artifact["package"]), str(artifact["activity"])
        expected_signer = str(artifact["signing"]["certificate_sha256"]).lower()
    except (OSError, UnicodeError, json.JSONDecodeError, KeyError, TypeError, ValueError) as exc:
        raise QAError(f"invalid probe artifact receipt: {path}") from exc
    if package != PACKAGE or activity != "dev.meomeoplayer.systemuiprobe.MainActivity":
        raise QAError("artifact receipt is for a different probe package/activity")
    if not re.fullmatch(r"[0-9a-f]{64}", expected_signer):
        raise QAError("probe artifact receipt has no valid signer certificate digest")
    if not artifact_path.is_file() or sha256_file(artifact_path) != expected_hash:
        raise QAError("probe artifact SHA-256 does not match its receipt")
    receipt["_receipt_path"], receipt["_artifact_path"] = str(path), str(artifact_path)
    return receipt


def parse_package_certificate_digests(package_dump: str) -> frozenset[str]:
    """Extract certificate digests only when dumpsys prints them explicitly.

    The exact APK byte hash is the authoritative installed identity in this
    runner.  Some Android builds also expose a certificate digest in
    `dumpsys package`; when present we cross-check it, but we never turn an
    unrelated package field into a signer claim.
    """
    digests: set[str] = set()
    for line in package_dump.splitlines():
        folded = line.casefold()
        if not any(marker in folded for marker in ("signature", "certificate", "signing")):
            continue
        for value in re.findall(r"(?<![0-9a-f])([0-9a-f]{64})(?![0-9a-f])", line,
                                flags=re.IGNORECASE):
            digests.add(value.lower())
        for value in re.findall(r"(?<![0-9a-f])((?:[0-9a-f]{2}:){31}[0-9a-f]{2})(?![0-9a-f])",
                                line, flags=re.IGNORECASE):
            digests.add(value.replace(":", "").lower())
    return frozenset(digests)


def require_probe_absent(installed: bool) -> None:
    if installed:
        raise QAError("preexisting_probe_refused: probe package must be absent before QA")


def final_exit_code(status: str, restore_status: str) -> int:
    if restore_status != "restored":
        return 1
    return 0 if status == "completed" else 1


def restore_state_json(state: RestoreState) -> dict[str, Any]:
    return dataclasses.asdict(state)


class GuestQA:
    def __init__(self, binding: SessionBinding, artifact: Mapping[str, Any],
                 output: Path, *, timeout: float, grant_notifications_for_media: bool,
                 profiles: Sequence[Profile] | None = None,
                 check_physical_navigation: bool = False) -> None:
        self.binding, self.artifact = binding, artifact
        self.output, self.timeout = output.expanduser().resolve(), timeout
        self.grant_notifications_for_media = grant_notifications_for_media
        self.check_physical_navigation = check_physical_navigation
        self.profiles = tuple(profiles) if profiles is not None else PROFILES
        if not self.profiles:
            raise QAError("at least one profile must be selected")
        self.remote_prefix = f"{REMOTE_ROOT}/{uuid.uuid4().hex}"
        self.restore_state: RestoreState | None = None
        self.baseline_notification_inventory: dict[str, Any] = {
            "status": "unknown", "record_count": None, "records": [],
        }
        self.boot_id: str | None = None
        # Set only from the fenced wm density read in set_profile(), or from
        # the same fenced read by permission_action_density().  Never infer
        # this value from a screenshot, host scale, or profile name alone.
        self._active_display_density: int | None = None
        self.probe_uid: int | None = None
        self._last_permission_reachability: dict[str, Any] | None = None
        self.mutation_started = False
        self.mutation_log: list[dict[str, Any]] = []
        self.report: dict[str, Any] = {
            "schema": "meomeo.guest-systemui-surface-qa.v2", "status": "prepared",
            "started_at_utc": utc_now(), "session": binding.identity(),
            "artifact_receipt": artifact.get("_receipt_path"),
            "artifact_sha256": artifact["artifact"]["sha256"],
            "owned_remote_prefix": self.remote_prefix,
            "profiles": [dataclasses.asdict(profile) for profile in self.profiles],
            "available_profiles": [dataclasses.asdict(profile) for profile in PROFILES],
            "selected_profiles": [profile.name for profile in self.profiles],
            "physical_navigation_check_requested": check_physical_navigation,
            "surfaces": [], "mutation_log": self.mutation_log,
            "restore": {"status": "not_started", "errors": []},
            "limits": [
                "XML and PNG are captured separately and are not an atomic frame proof.",
                "Semantic acceptance requires the current focused package to equal the semantic node package (unless an explicit surface mapping exists), a producer-visible node fully contained by the hierarchy viewport, and an enabled semantic anchor; an explicit visible-to-user=false is rejected.",
                "The optional media surface is skipped unless explicitly requested.",
                "The runner reads the effective long-press power policy before dispatch; unsupported policies are recorded as skipped without sending a long-press.",
                "Keyguard capture toggles the global interactive state in a bounded off/on sequence and is unavailable when the awake state reports mKeyguardShowing=false; no secure lock settings are changed.",
                "Physical navigation uses bounded ADB edge swipes only; a physical trackpad event remains unverified by this harness.",
            ],
        }
        self._write_report()

    def _write_report(self) -> None:
        atomic_write_json(self.output / "run.json", self.report)

    def _raw_command(self, args: Sequence[str], timeout: float | None = None) -> ADBResult:
        command = [str(self.binding.adb_path), "-H", "127.0.0.1",
                   "-P", str(self.binding.adb_server_port), "-s", self.binding.adb_serial, *args]
        try:
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=timeout or self.timeout,
                check=False, env={**os.environ,
                "ANDROID_ADB_SERVER_PORT": str(self.binding.adb_server_port),
                "ADB_SERVER_SOCKET": f"tcp:127.0.0.1:{self.binding.adb_server_port}"},
            )
        except subprocess.TimeoutExpired as exc:
            raise ADBTimeout(f"ADB command timed out: {args[:3]}") from exc
        if len(result.stdout.encode()) > MAX_COMMAND_OUTPUT_BYTES or len(result.stderr.encode()) > MAX_COMMAND_OUTPUT_BYTES:
            raise QAError("ADB command output exceeded bounded size")
        return ADBResult(tuple(command), result.returncode, result.stdout, result.stderr)

    def _read_boot_id_unfenced(self) -> str:
        result = self._raw_command(("shell", "cat", "/proc/sys/kernel/random/boot_id"), timeout=10)
        if result.returncode:
            raise FenceError("could not read guest boot ID")
        values = result.stdout.strip().splitlines()
        boot = values[0] if values else ""
        if not BOOT_ID_RE.fullmatch(boot):
            raise FenceError("guest returned an invalid boot ID")
        return boot

    def fence(self) -> None:
        current = load_session(self.binding.session_path)
        if not same_session_identity(self.binding, current):
            raise FenceError("runtime session identity changed; refusing to continue")
        verify_process(current)
        verify_discovery(current)
        boot = self._read_boot_id_unfenced()
        if self.boot_id is None:
            self.boot_id = boot
        elif self.boot_id != boot:
            raise FenceError("guest boot ID changed; refusing to continue")

    def ready(self) -> None:
        self.fence()
        state = self._raw_command(("get-state",), timeout=10)
        if state.returncode != 0 or state.stdout.strip() != "device":
            raise FenceError("private ADB device is not ready")
        devices = self._raw_command(("devices",), timeout=10)
        if devices.returncode != 0 or not any(
            line.startswith(self.binding.adb_serial + "\tdevice")
            for line in devices.stdout.splitlines()
        ):
            raise FenceError("selected private ADB serial is not attached")
        boot = self._raw_command(("shell", "getprop", "sys.boot_completed"), timeout=10)
        if boot.returncode != 0 or boot.stdout.strip() != "1":
            raise FenceError("guest boot is not complete")
        self.fence()
        self.report["boot_id"] = self.boot_id
        self._write_report()

    @staticmethod
    def _mutation_is_allowlisted(args: Sequence[str], label: str, remote_prefix: str,
                                install_path: str | None = None) -> bool:
        if (
            label not in MUTATION_LABELS
            and not label.startswith("tap-permission:")
            and not label.startswith("ui-dump:")
            and not label.startswith("scroll-probe:")
            and not label.startswith("scroll-permission:")
            and not label.startswith("edge-navigation:")
        ):
            return False
        if args[:1] == ["install"]:
            return (label == "install-probe" and install_path is not None
                    and list(args) == ["install", "--no-streaming", install_path])
        if args[:1] == ["uninstall"]:
            return label == "uninstall-probe" and list(args[1:]) == [PACKAGE]
        if args[:2] == ["shell", "wm"] and args[2:3] == ["density"]:
            return label in {"wm-density-profile", "density-restore"}
        if args[:4] == ["shell", "settings", "put", "system"] and args[4:5] == ["font_scale"]:
            return label in {"font-scale-profile", "font-scale-restore"}
        if args[:4] == ["shell", "settings", "delete", "system"] and args[4:5] == ["font_scale"]:
            return label == "font-scale-restore"
        if args[:4] == ["shell", "settings", "put", "secure"] and args[4:5] == ["ui_night_mode"]:
            return label == "night-mode-restore"
        if args[:4] == ["shell", "settings", "delete", "secure"] and args[4:5] == ["ui_night_mode"]:
            return label == "night-mode-restore"
        if args[:4] == ["shell", "settings", "put", "system"] and args[4:5] == ["system_locales"]:
            return label == "locale-restore"
        if args[:4] == ["shell", "settings", "delete", "system"] and args[4:5] == ["system_locales"]:
            return label == "locale-restore"
        if args[:3] == ["shell", "am", "start"]:
            normal_start = ["shell", "am", "start", "-W", "-n", ACTIVITY]
            edge_start = normal_start + [
                "--es", EDGE_NAVIGATION_MODE_EXTRA, EDGE_NAVIGATION_MODE_VALUE,
            ]
            return (
                (label == "start-probe" and list(args) == normal_start)
                or (label == "start-probe-edge" and list(args) == edge_start)
            )
        if args[:3] == ["shell", "am", "force-stop"]:
            return label == "force-stop-probe" and list(args[3:4]) == [PACKAGE]
        if args[:4] == ["shell", "cmd", "statusbar", "expand-notifications"]:
            return label == "expand-notifications"
        if args[:3] == ["shell", "input", "keyevent"]:
            key = args[-1]
            if key == "KEYCODE_POWER" and "--longpress" in args:
                return label == "key-power-menu"
            return KEYEVENT_LABELS.get(key) == label
        if args[:3] == ["shell", "input", "tap"]:
            return label.startswith("tap-permission:")
        if args[:3] == ["shell", "input", "swipe"]:
            if label.startswith("edge-navigation:"):
                return edge_navigation_swipe_is_allowlisted(args, label)
            if (
                not (label.startswith("scroll-probe:") or label.startswith("scroll-permission:"))
                or len(args) != 8
            ):
                return False
            try:
                coordinates = [int(value) for value in args[3:8]]
            except ValueError:
                return False
            x1, y1, x2, y2, duration = coordinates
            return (
                min(x1, y1, x2, y2) >= 0
                and x1 == x2
                and y1 > y2
                and 100 <= duration <= 1000
            )
        if args[:3] == ["shell", "mkdir", "-p"]:
            return label == "mkdir-remote" and list(args[3:4]) == [remote_prefix]
        if args[:3] == ["shell", "uiautomator", "dump"]:
            return label.startswith("ui-dump:") and len(args) == 4 and args[3].startswith(remote_prefix + "/")
        if args[:3] == ["shell", "rm", "-rf"]:
            return label == "rm-remote" and list(args[3:4]) == [remote_prefix]
        return False

    def adb(self, args: Sequence[str], *, label: str, mutate: bool = False,
            check: bool = True, timeout: float | None = None) -> ADBResult:
        if mutate and not self._mutation_is_allowlisted(
            args, label, self.remote_prefix,
            install_path=str(self.artifact["artifact"]["path"]) if args[:1] == ["install"] else None,
        ):
            raise QAError(f"mutation is not allowlisted: {label} {list(args)}")
        self.fence()
        if mutate:
            self.mutation_started = True
        mutation = {
            "label": label, "argv": list(args), "mutating": mutate,
            "allowlisted": True if mutate else None, "pre_fence": "passed",
            "post_fence": "not_required", "returncode": None,
            "intent_recorded_at_utc": utc_now(), "dispatch": "not_started",
        }
        self.mutation_log.append(mutation)
        self._write_report()
        mutation["dispatch"] = "started"
        mutation["dispatch_started_at_utc"] = utc_now()
        self._write_report()
        try:
            result = self._raw_command(args, timeout=timeout)
        except ADBTimeout as exc:
            mutation.update({
                "dispatch": "timeout", "dispatch_finished_at_utc": utc_now(),
                "outcome": "timeout", "error": str(exc),
            })
            self._write_report()
            raise
        except Exception as exc:
            mutation.update({
                "dispatch": "failed", "dispatch_finished_at_utc": utc_now(),
                "outcome": "dispatch_failed", "error": str(exc),
            })
            self._write_report()
            raise
        mutation.update({
            "dispatch": "completed", "dispatch_finished_at_utc": utc_now(),
            "returncode": result.returncode,
            "outcome": "completed" if result.returncode == 0 else "command_failed",
        })
        if mutate:
            try:
                self.fence()
                mutation["post_fence"] = "passed"
            except Exception as exc:
                mutation.update({"post_fence": "failed", "outcome": "post_fence_failed",
                                 "error": str(exc)})
                self._write_report()
                raise
        self._write_report()
        if check and result.returncode != 0:
            message = (result.stderr or result.stdout).strip().replace("\n", " ")
            raise QAError(f"ADB command failed ({result.returncode}): {message[:400]}")
        return result

    def shell(self, *args: str, label: str, mutate: bool = False, check: bool = True,
              timeout: float | None = None) -> str:
        return self.adb(
            ["shell", *args], label=label, mutate=mutate, check=check, timeout=timeout,
        ).stdout

    def shell_bytes(self, *args: str, timeout: float | None = None) -> bytes:
        self.fence()
        command = [str(self.binding.adb_path), "-H", "127.0.0.1",
                   "-P", str(self.binding.adb_server_port), "-s", self.binding.adb_serial,
                   "exec-out", *args]
        try:
            result = subprocess.run(
                command, capture_output=True, timeout=timeout or self.timeout, check=False,
                env={**os.environ,
                     "ANDROID_ADB_SERVER_PORT": str(self.binding.adb_server_port),
                     "ADB_SERVER_SOCKET": f"tcp:127.0.0.1:{self.binding.adb_server_port}"},
            )
        except subprocess.TimeoutExpired as exc:
            raise QAError("ADB binary shell command timed out") from exc
        if result.returncode != 0:
            raise QAError(f"ADB binary exec-out command failed: {args[:2]}")
        if len(result.stdout) > MAX_COMMAND_OUTPUT_BYTES:
            raise QAError("ADB binary shell output exceeded bounded size")
        self.fence()
        return result.stdout

    def save_baseline(self) -> None:
        density_output = self.shell("wm", "density", label="read-density")
        override, physical = parse_density(density_output)
        if physical is None:
            raise QAError("baseline physical density is unavailable")
        font = normal_setting(self.shell("settings", "get", "system", "font_scale", label="read-font-scale"))
        night = normal_setting(self.shell("settings", "get", "secure", "ui_night_mode", label="read-night-mode"))
        locales = normal_setting(self.shell("settings", "get", "system", "system_locales", label="read-system-locales"))
        interactive = parse_interactive(self.shell("dumpsys", "power", label="read-power"))
        if interactive is None:
            raise QAError("baseline interactive state is unavailable")
        notification_result = self.adb(
            ["shell", "dumpsys", "notification", "--noredact"],
            label="read-baseline-notifications", check=False,
        )
        if notification_result.returncode == 0:
            self.baseline_notification_inventory = notification_inventory(
                notification_result.stdout
            )
        else:
            self.baseline_notification_inventory = {
                "status": "unknown", "record_count": None, "records": [],
                "read_error": f"dumpsys notification returned {notification_result.returncode}",
            }
        self.restore_state = RestoreState(
            density_override=override, physical_density=physical, font_scale=font,
            night_mode=night, system_locales=locales, interactive=interactive,
            camera_permission=self.permission_state("android.permission.CAMERA"),
            notification_permission=self.permission_state("android.permission.POST_NOTIFICATIONS"),
        )
        self.report["baseline"] = {
            "density_output": density_output.strip(), "density_override": override,
            "physical_density": physical, "font_scale": font, "night_mode": night,
            "system_locales": locales, "interactive": interactive,
            "camera_permission": self.restore_state.camera_permission,
            "notification_permission": self.restore_state.notification_permission,
            "notification_inventory": self.baseline_notification_inventory,
        }
        self._write_report()

    def permission_state(self, permission: str) -> str:
        if permission not in {"android.permission.CAMERA", "android.permission.POST_NOTIFICATIONS"}:
            raise QAError("permission inspection is restricted to the owned probe's requests")
        user = self.shell("am", "get-current-user", label="read-current-user").strip()
        if not user.isdecimal():
            raise QAError("current Android user is unavailable for permission inspection")
        result = self.adb(["shell", "dumpsys", "package", PACKAGE],
                          label="read-permission", check=False)
        if result.returncode != 0:
            return "unknown"
        return parse_probe_permission(result.stdout, permission, int(user))

    def package_state(self) -> dict[str, Any]:
        result = self.adb(["shell", "pm", "list", "packages", "-U", PACKAGE],
                           label="read-package-inventory", check=False)
        if result.returncode != 0:
            raise QAError("could not inspect probe package inventory")
        rows = [line.strip() for line in result.stdout.splitlines()
                if line.strip().startswith(f"package:{PACKAGE}")]
        if not rows:
            return {
                "installed": False, "paths": [], "uid": None, "sha256": None,
                "signer_cert_sha256": None, "signer_digests_observed": [],
            }
        if len(rows) != 1:
            raise QAError("probe package inventory is ambiguous")
        uid_match = re.search(r"\buid:(\d+)\b", rows[0])
        paths_result = self.adb(["shell", "pm", "path", PACKAGE],
                                label="read-package-path", check=False)
        paths = [line.split(":", 1)[1].strip() for line in paths_result.stdout.splitlines()
                 if line.startswith("package:") and "/" in line]
        digest = None
        if len(paths) == 1:
            digest_result = self.adb(["shell", "sha256sum", paths[0]],
                                     label="read-package-digest", check=False)
            match = re.search(r"\b([0-9a-fA-F]{64})\b", digest_result.stdout)
            digest = match.group(1).lower() if match else None
        package_dump = self.adb(["shell", "dumpsys", "package", PACKAGE],
                                label="read-package-signing", check=False)
        signer_digests = parse_package_certificate_digests(package_dump.stdout)
        return {"installed": True, "paths": paths,
                "uid": int(uid_match.group(1)) if uid_match else None, "sha256": digest,
                "signer_cert_sha256": next(iter(signer_digests), None) if len(signer_digests) == 1 else None,
                "signer_digests_observed": sorted(signer_digests)}

    def _expected_artifact_identity(self) -> tuple[str, str]:
        artifact = self.artifact.get("artifact")
        if not isinstance(artifact, Mapping):
            raise QAError("probe artifact identity is unavailable")
        expected_hash = str(artifact.get("sha256", "")).lower()
        signing = artifact.get("signing")
        expected_signer = str(signing.get("certificate_sha256", "")).lower() if isinstance(signing, Mapping) else ""
        if not re.fullmatch(r"[0-9a-f]{64}", expected_hash):
            raise QAError("probe artifact APK digest is unavailable")
        if not re.fullmatch(r"[0-9a-f]{64}", expected_signer):
            raise QAError("probe artifact signer digest is unavailable")
        return expected_hash, expected_signer

    def reconcile_install_attempt(self) -> bool:
        """Resolve an interrupted install before any owned cleanup.

        Only an absent package or the exact APK bytes from this receipt are
        safe outcomes.  An existing package with another digest, signer, or
        incomplete identity blocks uninstall rather than being guessed as
        run-owned.
        """
        if self.restore_state is None or not self.restore_state.install_attempted:
            return False
        expected_hash, expected_signer = self._expected_artifact_identity()
        observed = self.package_state()
        reconciliation: dict[str, Any] = {
            "observed_installed": bool(observed.get("installed")),
            "observed_sha256": observed.get("sha256"),
            "observed_signer_cert_sha256": observed.get("signer_cert_sha256"),
            "expected_sha256": expected_hash,
            "expected_signer_cert_sha256": expected_signer,
            "signer_binding": "exact APK hash binds installed signer to receipt signer",
        }
        if not observed.get("installed"):
            reconciliation["outcome"] = "absent_after_attempt"
            self.restore_state.install_reconciliation = reconciliation
            self._write_report()
            return False
        if observed.get("sha256") != expected_hash:
            reconciliation["outcome"] = "ambiguous_digest_mismatch"
            self.restore_state.install_reconciliation = reconciliation
            self._write_report()
            raise QAError("install outcome ambiguous; installed package digest does not match receipt")
        observed_signers = set(observed.get("signer_digests_observed") or [])
        if observed_signers and expected_signer not in observed_signers:
            reconciliation["outcome"] = "ambiguous_signer_mismatch"
            self.restore_state.install_reconciliation = reconciliation
            self._write_report()
            raise QAError("install outcome ambiguous; installed package signer does not match receipt")
        reconciliation["outcome"] = "exact_receipt_identity"
        self.restore_state.install_reconciliation = reconciliation
        self.restore_state.installed_by_run = True
        self.restore_state.package_matches_artifact = True
        self.probe_uid = observed.get("uid")
        self._write_report()
        return True

    def ensure_package(self) -> None:
        if self.restore_state is None:
            raise QAError("baseline must be captured before package installation")
        current = self.package_state()
        self.restore_state.package_preexisting = bool(current["installed"])
        require_probe_absent(bool(current["installed"]))
        self.restore_state.install_attempted = True
        self.report["package"] = restore_state_json(self.restore_state)
        self._write_report()
        try:
            self.adb(["install", "--no-streaming", str(self.artifact["_artifact_path"])],
                     label="install-probe", mutate=True, timeout=120)
        except Exception:
            # Restore will perform the same reconciliation under its session
            # fence.  Do not mark the package owned merely because dispatch
            # started.
            raise
        after = self.package_state()
        if not after["installed"]:
            raise QAError("probe package is absent after install")
        expected, expected_signer = self._expected_artifact_identity()
        if after["sha256"] != expected:
            raise QAError("installed probe APK SHA-256 differs from host artifact")
        observed_signers = set(after.get("signer_digests_observed") or [])
        if observed_signers and expected_signer not in observed_signers:
            raise QAError("installed probe signer certificate differs from host artifact")
        self.restore_state.installed_by_run = True
        self.restore_state.package_matches_artifact = True
        self.restore_state.install_reconciliation = {
            "outcome": "exact_receipt_identity",
            "observed_sha256": after["sha256"],
            "observed_signer_cert_sha256": after.get("signer_cert_sha256"),
            "expected_sha256": expected,
            "expected_signer_cert_sha256": expected_signer,
            "signer_binding": "exact APK hash binds installed signer to receipt signer",
        }
        self.probe_uid = after.get("uid")
        self._write_report()

    def set_profile(self, profile: Profile) -> None:
        self.adb(["shell", "wm", "density", str(profile.density)],
                  label="wm-density-profile", mutate=True)
        self.adb(["shell", "settings", "put", "system", "font_scale", profile.font_scale],
                  label="font-scale-profile", mutate=True)
        deadline = time.monotonic() + 20.0
        while time.monotonic() < deadline:
            density = self.shell("wm", "density", label="read-profile-density")
            font = normal_setting(self.shell("settings", "get", "system", "font_scale",
                                              label="read-profile-font"))
            override, physical = parse_density(density)
            effective_density = override if override is not None else physical
            if effective_density == profile.density and effective_float(font) == float(profile.font_scale):
                self._active_display_density = effective_density
                return
            time.sleep(0.35)
        raise QAError(f"profile did not settle: {profile.name}")

    def permission_action_density(self) -> int:
        """Return the current guest density from a fenced display read."""
        density = self._active_display_density
        if density is None:
            output = self.shell("wm", "density", label="read-profile-density")
            override, physical = parse_density(output)
            density = override if override is not None else physical
            if density is None:
                raise SurfaceError(
                    "permission action visibility has no fenced guest display density"
                )
            self._active_display_density = density
        return density

    def _record_ui_dump_rejection(self, name: str, attempt: int, data: bytes,
                                  reason: str) -> dict[str, Any]:
        """Retain bounded evidence for a rejected hierarchy without changing the gate.

        The hash and ``full_bytes`` describe the complete rejected ``exec-out``
        payload.  Only the first bounded prefix is written so a malformed or
        unexpectedly large guest response cannot inflate the QA artifact.
        """
        safe_name = re.sub(r"[^A-Za-z0-9_.-]+", "_", name).strip("._-") or "ui-dump"
        destination = (
            self.output / "diagnostics" / "ui-dumps" / safe_name
            / f"attempt-{attempt:02d}.bin"
        )
        retained = data[:MAX_UI_DUMP_DIAGNOSTIC_BYTES]
        record: dict[str, Any] = {
            "name": name,
            "attempt": attempt,
            "path": str(destination),
            "full_bytes": len(data),
            "retained_bytes": len(retained),
            "sha256": hashlib.sha256(data).hexdigest(),
            "truncated": len(retained) < len(data),
            "reason": reason.replace("\n", " ")[:400],
        }
        try:
            destination.parent.mkdir(parents=True, exist_ok=True)
            destination.write_bytes(retained)
        except OSError as exc:
            # A diagnostic write must never replace the original QA failure.
            record["write_error"] = f"{type(exc).__name__}: {exc}"
        if isinstance(getattr(self, "report", None), dict):
            self.report.setdefault("ui_dump_rejections", []).append(record)
            self._write_report()
        return record

    def ui_dump(self, name: str, *, timeout: float | None = None) -> bytes:
        self.shell("mkdir", "-p", self.remote_prefix, label="mkdir-remote", mutate=True,
                   timeout=timeout)
        remote = f"{self.remote_prefix}/{name}.xml"
        last_error = "missing XML marker"
        for attempt in range(UI_DUMP_ATTEMPTS):
            self.shell("uiautomator", "dump", remote, label=f"ui-dump:{name}", mutate=True,
                       timeout=timeout)
            data = self.shell_bytes("cat", remote, timeout=timeout)
            if b"<?xml" in data or b"<hierarchy" in data:
                try:
                    xml_root(data)
                except SurfaceError as exc:
                    rejection_reason = str(exc)
                else:
                    return data
            else:
                rejection_reason = f"missing XML marker; bytes={len(data)}"
            diagnostic = self._record_ui_dump_rejection(
                name, attempt + 1, data, rejection_reason,
            )
            last_error = f"{rejection_reason}; diagnostic={diagnostic['path']}"
            if attempt + 1 < UI_DUMP_ATTEMPTS:
                time.sleep(UI_DUMP_RETRY_DELAY_SECONDS)
        raise SurfaceError(
            f"UiAutomator dump is not XML for {name} after {UI_DUMP_ATTEMPTS} attempts: "
            f"{last_error}"
        )

    def screenshot(self, *, timeout: float | None = None) -> bytes:
        return self.shell_bytes("screencap", "-p", timeout=timeout)

    def capture(self, profile: Profile, surface: str, xml: bytes, window: str,
                *, match: SemanticMatch | PowerGlobalActionsMatch | None = None,
                note: str = "",
                activity: str | None = None, screenshot_bytes: bytes | None = None,
                evidence: Mapping[str, Any] | None = None) -> Path:
        png = self.screenshot() if screenshot_bytes is None else screenshot_bytes
        validate_png(png)
        destination = self.output / "captures" / profile.name / surface
        destination.mkdir(parents=True, exist_ok=True)
        if activity is None:
            activity = self.shell("dumpsys", "activity", "activities", label="read-activity")
        power = self.shell("dumpsys", "power", label="read-power")
        (destination / "hierarchy.xml").write_bytes(xml)
        (destination / "screenshot.png").write_bytes(png)
        (destination / "window.txt").write_text(window, encoding="utf-8")
        (destination / "activity.txt").write_text(activity, encoding="utf-8")
        (destination / "power.txt").write_text(power, encoding="utf-8")
        record: dict[str, Any] = {
            "profile": dataclasses.asdict(profile), "surface": surface,
            "captured_at_utc": utc_now(), "note": note,
            "screenshot_sha256": hashlib.sha256(png).hexdigest(),
            "hierarchy_sha256": hashlib.sha256(xml).hexdigest(),
            "focused_package": focused_package(window),
            "semantic_match": dataclasses.asdict(match) if match else None,
            "interactive": parse_interactive(power),
        }
        if evidence is not None:
            record["evidence"] = dict(evidence)
        atomic_write_json(destination / "capture.json", record)
        return destination

    def wait_for_surface(self, spec: SurfaceSpec, name: str, seconds: float = 10.0) -> tuple[bytes, str, SemanticMatch]:
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            try:
                return xml, window, semantic_acceptance(window, xml, spec)
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(f"surface {name} did not reach semantic readiness: {last_reason}")

    def wait_for_probe_surface(
        self, name: str = "probe", seconds: float = 10.0,
    ) -> tuple[bytes, str, str, SemanticMatch]:
        """Wait for the owned MainActivity, UID, and a visible known anchor.

        At high density and font scale the probe's native ``ScrollView`` can
        legitimately place every action below the first viewport.  In that
        state readiness is established by the exact Activity/UID fence plus a
        package-owned native scroll container, then at most
        ``MAX_PROBE_SCROLL_ATTEMPTS`` gestures are derived from that fresh
        container until a real action anchor appears.
        The gesture is re-fenced after every hierarchy update; a headline or a
        synthetic container match alone never satisfies readiness.
        """
        deadline, last_reason = time.monotonic() + seconds, ""
        scroll_attempts = 0
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            activity = self.shell("dumpsys", "activity", "activities", label="read-activity")
            try:
                match = probe_main_activity_acceptance(
                    window, activity, xml, getattr(self, "probe_uid", None),
                )
                return xml, window, activity, match
            except SurfaceError as exc:
                last_reason = str(exc)
                # Do not dispatch a guessed swipe after an ownership failure.
                # The fallback is allowed only when the exact focused
                # ActivityRecord/UID is healthy and the current producer
                # hierarchy exposes a real native ScrollView.
                try:
                    probe_main_activity_identity(
                        window, activity, getattr(self, "probe_uid", None),
                    )
                    if scroll_attempts >= MAX_PROBE_SCROLL_ATTEMPTS:
                        raise SurfaceError(
                            "probe readiness scroll budget exhausted before a known action anchor"
                        )
                    before_signature = probe_scroll_signature(xml)
                    swipe = probe_scroll_swipe(xml, window)
                    if swipe is None or not before_signature:
                        raise SurfaceError(
                            "owned ProbeScrollView is unavailable before bounded readiness scroll"
                        )
                    self.adb(
                        ["shell", "input", "swipe", *(str(value) for value in swipe)],
                        label=f"scroll-probe:readiness-{scroll_attempts}", mutate=True,
                    )
                    scroll_attempts += 1
                    after_xml = self.ui_dump(
                        f"probe-readiness-after-scroll-{uuid.uuid4().hex}"
                    )
                    after_window = self.shell("dumpsys", "window", label="read-window-after-scroll")
                    after_activity = self.shell(
                        "dumpsys", "activity", "activities",
                        label="read-activity-after-scroll",
                    )
                    probe_main_activity_identity(
                        after_window, after_activity, getattr(self, "probe_uid", None),
                    )
                    after_signature = probe_scroll_signature(after_xml)
                    if not after_signature or after_signature == before_signature:
                        raise SurfaceError(
                            "owned ProbeScrollView did not expose geometry progress after readiness scroll"
                        )
                    after_viewport = probe_content_viewport(after_xml, after_window)
                    if after_viewport is None:
                        raise SurfaceError(
                            "owned probe hierarchy has no inset-safe viewport after readiness scroll"
                        )
                    match = find_visible_semantic_node(
                        after_xml, packages={PACKAGE}, labels=PROBE_CONTROL_LABELS,
                        require_clickable=True, viewport=after_viewport,
                    )
                    if match is not None:
                        return after_xml, after_window, after_activity, match
                except SurfaceError as fallback_error:
                    last_reason = f"{last_reason}; bounded scroll fallback: {fallback_error}"
            time.sleep(0.35)
        raise SurfaceError(f"surface {name} did not reach owned MainActivity readiness: {last_reason}")

    def wait_for_edge_navigation_surface(
        self, name: str = "physical-navigation", seconds: float = 10.0,
    ) -> tuple[bytes, str, str]:
        """Wait for the explicit non-scrollable edge-test probe mode."""
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-edge-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            activity = self.shell(
                "dumpsys", "activity", "activities", label="read-edge-activity",
            )
            try:
                probe_main_activity_identity(window, activity, getattr(self, "probe_uid", None))
                viewport = probe_content_viewport(xml, window)
                surface = find_probe_edge_surface(xml)
                if viewport is None or surface is None or not bounds_intersect(surface, viewport):
                    raise SurfaceError(
                        "edge mode has no dedicated non-scrollable surface in the safe frame"
                    )
                if find_probe_scroll_container(xml) is not None:
                    raise SurfaceError("edge mode exposes a package-owned scrollable container")
                if not probe_edge_signature(xml):
                    raise SurfaceError("edge mode has no stable semantic marker")
                return xml, window, activity
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"surface {name} did not reach non-scrollable edge readiness: {last_reason}"
        )

    def wait_for_recents_surface(
        self, name: str = "recents", seconds: float = 10.0,
    ) -> tuple[bytes, str, str, RecentsSurfaceMatch]:
        """Wait for Quickstep's exact RecentsActivity native anchors.

        UiAutomator dumps can take seconds while an app-switch transition is
        settling.  Read the hierarchy first, then take WindowManager and
        ActivityManager observations as a post-XML bracket.  This prevents a
        pre-transition focus sample from being paired with a post-transition
        hierarchy.  A malformed XML sample is retried within the same bounded
        wait, while a session fence error still propagates immediately.
        """
        deadline, last_reason = time.monotonic() + seconds, ""
        observations: list[dict[str, Any]] = []
        self._last_recents_poll_observations = observations
        poll_index = 0
        while time.monotonic() < deadline:
            poll_index += 1
            poll_started_at = utc_now()
            xml: bytes | None = None
            xml_error: str | None = None
            try:
                candidate = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
                # ui_dump validates the producer marker, but parsing here is
                # the actual XML-validity check used by this observer.
                xml_root(candidate)
                xml = candidate
            except SurfaceError as exc:
                # Do not catch QAError/FenceError: a dead or replaced session
                # must never be hidden behind a retryable surface failure.
                xml_error = str(exc)

            # These reads deliberately happen after the XML command.  They
            # are the owner/focus bracket for the hierarchy just observed.
            window = self.shell("dumpsys", "window", label="read-window-post-xml")
            activity = self.shell(
                "dumpsys", "activity", "activities", label="read-activity-post-xml",
            )
            focused = focused_component(window)
            top = top_resumed_activity_snapshot(activity)
            expected_component = f"{RECENTS_PACKAGE}/{RECENTS_ACTIVITY}"
            observation: dict[str, Any] = {
                "poll": poll_index,
                "poll_started_at_utc": poll_started_at,
                "observed_at_utc": utc_now(),
                "xml_valid": xml is not None,
                "xml_error": xml_error,
                "owner_state": {
                    "focused_component": focused,
                    "focused_package": focused_package(window),
                    "top_resumed": top,
                    "window_recents_owner": (
                        focused is not None
                        and _normalized_component(focused) == expected_component
                    ),
                    "activity_recents_owner": (
                        _normalized_component(top.get("component") or "")
                        == expected_component
                    ),
                },
            }
            if xml is not None:
                packages = xml_packages(xml)
                observation["xml_packages"] = packages
                observation["xml_package"] = packages[0] if len(packages) == 1 else None
                observation["recents_anchor_counts"] = recents_anchor_counts(xml)
            else:
                observation["xml_packages"] = []
                observation["xml_package"] = None
                observation["recents_anchor_counts"] = {
                    RECENTS_OVERVIEW_RESOURCE_ID: 0,
                    RECENTS_TASK_RESOURCE_ID: 0,
                    RECENTS_SCREENSHOT_RESOURCE_ID: 0,
                }

            if xml is None:
                last_reason = xml_error or "UiAutomator hierarchy was unavailable"
                observation["accepted"] = False
                observation["reason"] = last_reason
                observations.append(observation)
                time.sleep(0.35)
                continue
            try:
                match = recents_surface_acceptance(window, activity, xml)
                observation["accepted"] = True
                observation["reason"] = None
                observations.append(observation)
                self._last_recents_poll_observations = observations
                return xml, window, activity, match
            except SurfaceError as exc:
                last_reason = str(exc)
                observation["accepted"] = False
                observation["reason"] = last_reason
                observations.append(observation)
            time.sleep(0.35)
        raise RecentsSurfaceError(
            f"surface {name} did not reach native Recents readiness: {last_reason}",
            observations,
        )

    def wait_for_notification_surface(
        self, name: str, *, media: bool = False, seconds: float = 10.0,
    ) -> tuple[bytes, str, SemanticMatch]:
        """Wait for the expanded shade and the probe's active notification record."""
        deadline, last_reason = time.monotonic() + seconds, ""
        notification_id = "4102" if media else "4101"
        spec = self.notification_spec(media=media)
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            notification_result = self.adb(
                ["shell", "dumpsys", "notification", "--noredact"],
                label="read-notifications", check=False,
            )
            try:
                if notification_result.returncode != 0:
                    raise SurfaceError("dumpsys notification failed while waiting for owned surface")
                if media:
                    # Android 16's real media surface is the QS media
                    # carousel, not an expandable notification row.  Keep the
                    # returned SemanticMatch compatible with capture(), while
                    # the native parser enforces the carousel/title contract.
                    media_match = media_carousel_acceptance(window, xml)
                    match = media_match.semantic_match
                else:
                    match = semantic_acceptance(window, xml, spec)
                    if not notification_surface_evidence(xml, spec.labels):
                        raise SurfaceError(
                            "expanded shade lacks a visible notification row containing the probe label"
                        )
                if not owned_notification_present(
                    notification_result.stdout, notification_id=notification_id,
                ):
                    raise SurfaceError(
                        f"owned notification record {notification_id} is not active"
                    )
                if media:
                    media_result = self.adb(
                        ["shell", "dumpsys", "media_session"],
                        label="read-media-session", check=False,
                    )
                    if media_result.returncode != 0 or not owned_media_session_present(
                        media_result.stdout
                    ):
                        raise SurfaceError("owned MediaSession is not active")
                return xml, window, match
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"surface {name} did not reach owned notification readiness: {last_reason}"
        )

    def wait_for_permission_surface(
        self, name: str, seconds: float = 10.0,
    ) -> tuple[bytes, str, str, SemanticMatch]:
        """Wait for PermissionController plus an owned-caller task context."""
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            activity = self.shell("dumpsys", "activity", "activities", label="read-activity")
            try:
                expected_uid = getattr(self, "probe_uid", None)
                if not permission_dialog_attributed_to_probe(activity, expected_uid):
                    raise SurfaceError("permission dialog caller is not attributed to the owned probe")
                if not permission_dialog_has_probe_label(xml):
                    raise SurfaceError("permission dialog does not identify the owned probe label")
                # Use the current fenced guest density when deciding whether
                # an action's visible bounds meet the native 48dp target.
                # A clipped action is still a valid dialog anchor, so the
                # helper falls back to the owned message until the bounded
                # scroll path exposes a usable action.
                match = permission_dialog_surface_match(
                    xml, density=self.permission_action_density(),
                )
                return xml, window, activity, match
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(f"surface {name} did not reach attributed semantic readiness: {last_reason}")

    def wait_for_notification_empty(
        self, name: str, seconds: float = 10.0,
    ) -> tuple[bytes, str, NotificationStackMatch]:
        """Wait for an empty stack after baseline applicability was proven."""
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            try:
                match = notification_stack_acceptance(window, xml)
                if not notification_empty_evidence(xml):
                    raise SurfaceError(
                        "notification stack contains a visible row or lacks its AOSP empty-list anchor"
                    )
                return xml, window, match
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"surface {name} did not reach an evidenced empty notification list: {last_reason}"
        )

    def wait_for_notification_stack(
        self, name: str, seconds: float = 10.0,
    ) -> tuple[bytes, str, NotificationStackMatch]:
        """Wait for the expanded SystemUI stack, regardless of row contents."""
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            try:
                return xml, window, notification_stack_acceptance(window, xml)
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"surface {name} did not reach native notification-stack readiness: {last_reason}"
        )

    def wait_for_interactive(self, expected: bool, seconds: float = 6.0) -> None:
        """Wait for the global PowerManager wakefulness state to settle."""
        deadline, last_state = time.monotonic() + seconds, None
        while time.monotonic() < deadline:
            current = parse_interactive(self.shell("dumpsys", "power", label="read-power"))
            last_state = current
            if current is expected:
                return
            time.sleep(0.25)
        raise SurfaceError(
            f"global interactive state did not settle to {expected}: observed={last_state!r}"
        )

    def ensure_interactive(self, expected: bool, seconds: float = 6.0) -> None:
        """Toggle power only when the observed global state differs."""
        current = parse_interactive(self.shell("dumpsys", "power", label="read-power"))
        if current is None:
            raise SurfaceError("global interactive state is unknown; power toggle refused")
        if current != expected:
            self.adb(
                ["shell", "input", "keyevent", "KEYCODE_POWER"],
                label="key-power", mutate=True,
            )
            self.wait_for_interactive(expected, seconds=seconds)

    def wait_for_keyguard_surface(
        self, name: str = "keyguard", seconds: float = 10.0,
    ) -> tuple[bytes, str, str, SemanticMatch]:
        """Require an awake native keyguard before capturing it.

        The runner does not alter secure lock settings.  A guest that wakes to
        Home with ``mKeyguardShowing=false`` is a valid device configuration,
        but it has no keyguard surface for this acceptance run and is reported
        as unavailable rather than represented by a Home screenshot.
        """
        deadline, last_reason = time.monotonic() + seconds, ""
        spec = SurfaceSpec(
            frozenset(SYSTEM_UI_PACKAGES), frozenset(SYSTEM_UI_PACKAGES),
            ("Emergency", "Enter PIN", "Swipe up to unlock", "Lock screen"),
        )
        while time.monotonic() < deadline:
            power = self.shell("dumpsys", "power", label="read-keyguard-power")
            interactive = parse_interactive(power)
            if interactive is not True:
                last_reason = f"screen is not globally interactive: {interactive!r}"
                time.sleep(0.25)
                continue
            window = self.shell("dumpsys", "window", label="read-keyguard-window")
            activity = self.shell(
                "dumpsys", "activity", "activities", label="read-keyguard-activity",
            )
            keyguard = parse_keyguard_showing(window, activity)
            if keyguard is False:
                raise SurfaceError(
                    "keyguard unavailable after wake: mKeyguardShowing=false"
                )
            if keyguard is not True:
                last_reason = "keyguard state is unavailable or contradictory"
                time.sleep(0.25)
                continue
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            try:
                return xml, window, activity, semantic_acceptance(window, xml, spec)
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"surface {name} did not reach an awake native keyguard: {last_reason}"
        )

    def wait_for_focusless_capture(self, name: str, seconds: float = 5.0) -> tuple[bytes, str]:
        deadline = time.monotonic() + seconds
        last_xml, last_window = b"", ""
        while time.monotonic() < deadline:
            last_window = self.shell("dumpsys", "window", label="read-window")
            last_xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            if focused_package(last_window):
                return last_xml, last_window
            time.sleep(0.35)
        raise SurfaceError("no focused window package for capture")

    def wait_for_volume_surface(
        self, name: str, seconds: float = 10.0,
    ) -> tuple[str, VolumeOverlayMatch]:
        """Wait for the exact AOSP VolumeDialog native overlay.

        VolumeDialog is intentionally non-focusable, so this path fences the
        known underlying guest focus separately and does not use the generic
        SystemUI semantic-node contract.
        """
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-volume-window")
            try:
                return window, volume_overlay_acceptance(window)
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"volume overlay did not reach native ownership readiness: {last_reason}"
        )

    def capture_volume_current(self, profile: Profile, surface: str = "volume-up") -> Path:
        """Capture VolumeDialog with an exact window identity bracket.

        The screenshot is taken while the overlay is proven visible.  The
        immediate post-screenshot WindowManager read must still contain the
        same native window identity.  UiAutomator XML is supplemental and is
        collected only after that PNG bracket; it is not used to invent focus
        ownership for this non-focusable surface.
        """
        before_window, before = self.wait_for_volume_surface(surface)
        png = self.screenshot()
        validate_png(png)
        after_window = self.shell(
            "dumpsys", "window", label="read-volume-window-after-png",
        )
        after = volume_overlay_acceptance(after_window)
        if after.identity != before.identity:
            raise SurfaceError(
                "VolumeDialog window identity changed across screenshot: "
                f"before={before.identity!r} after={after.identity!r}"
            )

        # XML is evidence about the rendered surface only; the exact native
        # overlay ownership was already proven by the WindowManager bracket.
        xml = self.ui_dump(f"volume-supplement-{uuid.uuid4().hex}")
        path = self.capture(
            profile, surface, xml, after_window, screenshot_bytes=png,
            note=(
                "native VolumeDialog overlay; non-focusable window ownership "
                "proven by WindowManager before/after PNG"
            ),
            evidence={
                "surface_kind": "volume_overlay",
                "ownership_source": "dumpsys_window",
                "focus_role": "underlying_guest_window",
                "window_identity_before_png": before.identity,
                "window_identity_after_png": after.identity,
                "same_window_identity": True,
                "focused_package_before_png": before.focused_package,
                "focused_package_after_png": after.focused_package,
                "type_value": after.type_value,
                "type_name": after.type_name,
                "owner_uid": after.owner_uid,
                "owner_package": after.owner_package,
                "owner_session": after.owner_session,
                "owner_session_package": after.owner_session_package,
                "uiautomator_xml_role": "supplemental_after_png",
            },
        )
        (path / "window-before-png.txt").write_text(before_window, encoding="utf-8")
        return path

    def capture_volume_with_bounded_rekey(self, profile: Profile) -> Path:
        """Send at most one retry volume key only when no overlay appeared."""
        self.adb(
            ["shell", "input", "keyevent", "KEYCODE_VOLUME_UP"],
            label="key-volume", mutate=True,
        )
        try:
            return self.capture_volume_current(profile)
        except SurfaceError as exc:
            # A retry is allowed only for the bounded readiness timeout.  A
            # window identity change or a failed PNG bracket must never be
            # papered over by another input event.
            if not str(exc).startswith("volume overlay did not reach native ownership readiness"):
                raise
        self.adb(
            ["shell", "input", "keyevent", "KEYCODE_VOLUME_UP"],
            label="key-volume", mutate=True,
        )
        return self.capture_volume_current(profile)

    def home(self) -> tuple[bytes, str, SemanticMatch]:
        self.adb(["shell", "input", "keyevent", "KEYCODE_HOME"], label="key-home", mutate=True)
        return self.wait_for_surface(HOME_SURFACE_SPEC, "home")

    def back(self) -> None:
        self.adb(["shell", "input", "keyevent", "KEYCODE_BACK"], label="key-back", mutate=True)
        time.sleep(0.25)

    def _validate_navigation_surface(
        self, expected: str, window: str, activity: str, xml: bytes,
    ) -> dict[str, Any]:
        """Validate one navigation snapshot against its expected foreground."""
        if expected == "probe":
            probe_main_activity_identity(window, activity, self.probe_uid)
            viewport = probe_content_viewport(xml, window)
            container = find_probe_scroll_container(xml)
            if viewport is None or container is None or not bounds_intersect(container, viewport):
                raise SurfaceError("owned probe has no visible native ScrollView in the safe frame")
            return {
                "surface_kind": "owned_probe_main_activity",
                "focused_component": focused_component(window),
                "scroll_container": container,
                "safe_viewport": viewport,
            }
        if expected == "probe-edge":
            probe_main_activity_identity(window, activity, self.probe_uid)
            viewport = probe_content_viewport(xml, window)
            surface = find_probe_edge_surface(xml)
            if viewport is None or surface is None or not bounds_intersect(surface, viewport):
                raise SurfaceError(
                    "edge mode has no dedicated non-scrollable surface in the safe frame"
                )
            if find_probe_scroll_container(xml) is not None:
                raise SurfaceError("edge mode exposes a package-owned scrollable container")
            if not probe_edge_signature(xml):
                raise SurfaceError("edge mode has no stable semantic marker")
            return {
                "surface_kind": "owned_probe_edge_main_activity",
                "focused_component": focused_component(window),
                "edge_surface": surface,
                "safe_viewport": viewport,
                "scrollable_ancestor": False,
            }
        if expected == "home":
            match = semantic_acceptance(window, xml, HOME_SURFACE_SPEC)
            return {
                "surface_kind": "launcher_home",
                "focused_package": focused_package(window),
                "semantic_match": dataclasses.asdict(match),
            }
        if expected == "recents":
            match = recents_surface_acceptance(window, activity, xml)
            return {
                "surface_kind": "quickstep_recents",
                "focused_component": match.focused_component,
                "overview_bounds": match.overview_bounds,
                "task_bounds": match.task_bounds,
                "semantic_match": dataclasses.asdict(match.screenshot),
            }
        raise SurfaceError(f"unsupported physical-navigation foreground: {expected!r}")

    def _capture_navigation_snapshot(
        self, profile: Profile, gesture: str, stage: str, expected: str,
    ) -> dict[str, Any]:
        """Capture WMS, ActivityManager, XML and PNG for one navigation state.

        The observations remain separate by design.  A post-PNG WMS/Activity
        read is stored as the authoritative foreground bracket for the image;
        the pre-PNG reads are retained so a reviewer can see whether the
        window changed while the screenshot was taken.
        """
        window_before = self.shell(
            "dumpsys", "window", label=f"physical-navigation-{gesture}-{stage}-window-before",
        )
        activity_before = self.shell(
            "dumpsys", "activity", "activities",
            label=f"physical-navigation-{gesture}-{stage}-activity-before",
        )
        xml = self.ui_dump(f"physical-navigation-{gesture}-{stage}-{uuid.uuid4().hex}")
        validation_errors: list[str] = []
        before_semantics: dict[str, Any] = {}
        try:
            before_semantics = self._validate_navigation_surface(
                expected, window_before, activity_before, xml,
            )
        except SurfaceError as exc:
            validation_errors.append(f"before_png: {exc}")
        png = self.screenshot()
        validate_png(png)
        window_after = self.shell(
            "dumpsys", "window", label=f"physical-navigation-{gesture}-{stage}-window-after",
        )
        activity_after = self.shell(
            "dumpsys", "activity", "activities",
            label=f"physical-navigation-{gesture}-{stage}-activity-after",
        )
        after_semantics: dict[str, Any] = {}
        try:
            after_semantics = self._validate_navigation_surface(
                expected, window_after, activity_after, xml,
            )
        except SurfaceError as exc:
            validation_errors.append(f"after_png: {exc}")

        destination = (
            self.output / "captures" / profile.name / "physical-navigation"
            / gesture / stage
        )
        destination.mkdir(parents=True, exist_ok=True)
        (destination / "hierarchy.xml").write_bytes(xml)
        (destination / "screenshot.png").write_bytes(png)
        (destination / "window-before-png.txt").write_text(window_before, encoding="utf-8")
        (destination / "activity-before-png.txt").write_text(activity_before, encoding="utf-8")
        (destination / "window.txt").write_text(window_after, encoding="utf-8")
        (destination / "activity.txt").write_text(activity_after, encoding="utf-8")
        before_top = top_resumed_activity_snapshot(activity_before)
        after_top = top_resumed_activity_snapshot(activity_after)
        before_nav = navigation_window_state(window_before)
        after_nav = navigation_window_state(window_after)
        record = {
            "profile": dataclasses.asdict(profile), "gesture": gesture, "stage": stage,
            "expected_foreground": expected,
            "captured_at_utc": utc_now(),
            "screenshot_sha256": hashlib.sha256(png).hexdigest(),
            "hierarchy_sha256": hashlib.sha256(xml).hexdigest(),
            "top_resumed_before_png": before_top,
            "top_resumed_after_png": after_top,
            "navigation_window_before_png": before_nav,
            "navigation_window_after_png": after_nav,
            "before_semantics": before_semantics,
            "after_semantics": after_semantics,
            "validation_errors": validation_errors,
            "separate_observations": True,
        }
        atomic_write_json(destination / "capture.json", record)
        return {
            "path": str(destination), "xml": xml, "window": window_after,
            "activity": activity_after, "top": after_top, "nav": after_nav,
            "semantics": after_semantics, "before_top": before_top,
            "before_nav": before_nav, "before_semantics": before_semantics,
            "validation_errors": validation_errors, "record": record,
        }

    def _record_navigation_capture(
        self, profile: Profile, gesture: str, before: Mapping[str, Any],
        after: Mapping[str, Any], evidence: Mapping[str, Any],
    ) -> None:
        self.report["surfaces"].append({
            "profile": profile.name,
            "surface": f"physical-navigation-{gesture}",
            "status": "captured",
            "path": str(Path(before["path"]).parent),
            "recorded_at_utc": utc_now(),
            "evidence": dict(evidence),
            "before_capture": before["path"],
            "after_capture": after["path"],
        })
        self._write_report()

    @staticmethod
    def _assert_edge_navigation_unchanged(
        before: Mapping[str, Any], after: Mapping[str, Any],
    ) -> dict[str, Any]:
        if before.get("validation_errors") or after.get("validation_errors"):
            raise SurfaceError(
                "edge-navigation snapshot did not retain owned probe foreground: "
                + "; ".join((*before.get("validation_errors", []), *after.get("validation_errors", [])))
            )
        before_component = before["top"].get("component")
        after_component = after["top"].get("component")
        if (
            _normalized_component(before_component or "") != _normalized_component(ACTIVITY)
            or _normalized_component(after_component or "") != _normalized_component(ACTIVITY)
            or before_component != after_component
        ):
            raise SurfaceError(
                "edge swipe changed the top-resumed probe activity: "
                f"before={before_component!r} after={after_component!r}"
            )
        for label, snapshot in (("before", before), ("after", after)):
            nav = snapshot["nav"]
            if nav.get("present") is not False:
                raise SurfaceError(
                    f"{label} navigation-window state is not proven hidden: {nav.get('status')!r}"
                )
        before_signature = probe_navigation_signature(before["xml"])
        after_signature = probe_navigation_signature(after["xml"])
        if before_signature != after_signature:
            raise SurfaceError("edge swipe changed the owned probe semantic geometry")
        return {
            "top_resumed_unchanged": True,
            "navigation_window_hidden_before": True,
            "navigation_window_hidden_after": True,
            "probe_geometry_unchanged": True,
        }

    @staticmethod
    def _assert_key_navigation_foreground(
        snapshot: Mapping[str, Any], expected: str,
    ) -> None:
        component = snapshot["top"].get("component")
        if not component or "/" not in component:
            raise SurfaceError(
                f"{expected} key did not expose a top-resumed ActivityRecord: {component!r}"
            )
        package = component.split("/", 1)[0].casefold()
        if expected == "home" and package not in {item.casefold() for item in LAUNCHER_PACKAGES}:
            raise SurfaceError(
                f"Home key foreground is not a launcher activity: {component!r}"
            )
        if expected == "recents" and _normalized_component(component) != _normalized_component(
            f"{RECENTS_PACKAGE}/{RECENTS_ACTIVITY}"
        ):
            raise SurfaceError(
                f"Recent key foreground is not Quickstep RecentsActivity: {component!r}"
            )

    def run_physical_navigation(self, profile: Profile) -> None:
        """Run optional edge/key navigation checks on the real owned probe."""
        profile_report: dict[str, Any] = {
            "profile": profile.name,
            "edge_swipes": [],
            "key_controls": [],
            "physical_trackpad": {
                "status": "unverified",
                "reason": "ADB input cannot prove a physical trackpad event",
            },
        }
        self.report.setdefault("physical_navigation", {"profiles": []})["profiles"].append(profile_report)
        self._write_report()

        for direction in EDGE_NAVIGATION_DIRECTIONS:
            surface = f"physical-navigation-edge-{direction}"
            before: dict[str, Any] | None = None
            after: dict[str, Any] | None = None
            try:
                self.launch_probe(edge_navigation=True)
                before = self._capture_navigation_snapshot(
                    profile, f"edge-{direction}", "before", "probe-edge",
                )
                if before["validation_errors"]:
                    raise SurfaceError("; ".join(before["validation_errors"]))
                plan = probe_edge_navigation_swipe(
                    before["xml"], before["window"], direction, edge_mode=True,
                )
                self.adb(
                    ["shell", "input", "swipe", *(str(value) for value in plan.coordinates)],
                    label=f"edge-navigation:{direction}", mutate=True,
                )
                time.sleep(0.2)
                after = self._capture_navigation_snapshot(
                    profile, f"edge-{direction}", "after", "probe-edge",
                )
                evidence = self._assert_edge_navigation_unchanged(before, after)
                evidence.update({
                    "direction": direction,
                    "coordinates": plan.coordinates,
                    "display_viewport": plan.display_viewport,
                    "safe_viewport": plan.safe_viewport,
                    "scroll_container": plan.scroll_container,
                    "edge_surface_kind": "dedicated_non_scrollable_surface",
                    "scrollable_hit_before_dispatch": False,
                    "obstacle_count": plan.obstacle_count,
                })
                profile_report["edge_swipes"].append({
                    "direction": direction, "status": "captured", "evidence": evidence,
                })
                self._record_navigation_capture(profile, f"edge-{direction}", before, after, evidence)
            except FenceError:
                raise
            except (SurfaceError, QAError) as exc:
                details: dict[str, Any] = {"direction": direction}
                if before is not None:
                    details["before_capture"] = before.get("path")
                if after is not None:
                    details["after_capture"] = after.get("path")
                self.record_failure(profile, surface, exc, details=details)
                profile_report["edge_swipes"].append({
                    "direction": direction, "status": "incomplete", "reason": str(exc),
                    **details,
                })
            finally:
                try:
                    self.home()
                except Exception:
                    pass

        key_cases = (
            ("key-home", "probe", "home", "KEYCODE_HOME", "home"),
            ("key-app-switch", "home", "recents", "KEYCODE_APP_SWITCH", "recents"),
            ("key-back", "probe", "home", "KEYCODE_BACK", "back"),
        )
        for gesture, before_expected, after_expected, keycode, _label in key_cases:
            surface = f"physical-navigation-{gesture}"
            before = after = None
            try:
                if before_expected == "probe":
                    self.launch_probe()
                else:
                    self.home()
                before = self._capture_navigation_snapshot(
                    profile, gesture, "before", before_expected,
                )
                if before["validation_errors"]:
                    raise SurfaceError("; ".join(before["validation_errors"]))
                self.adb(
                    ["shell", "input", "keyevent", keycode],
                    label=KEYEVENT_LABELS[keycode], mutate=True,
                )
                recents_poll_observations: list[dict[str, Any]] | None = None
                if after_expected == "home":
                    self.wait_for_surface(HOME_SURFACE_SPEC, f"physical-{gesture}")
                else:
                    self.wait_for_recents_surface(f"physical-{gesture}")
                    recents_poll_observations = list(
                        getattr(self, "_last_recents_poll_observations", [])
                    )
                after = self._capture_navigation_snapshot(
                    profile, gesture, "after", after_expected,
                )
                if after["validation_errors"]:
                    raise SurfaceError("; ".join(after["validation_errors"]))
                self._assert_key_navigation_foreground(before, before_expected)
                self._assert_key_navigation_foreground(after, after_expected)
                if after["nav"].get("present") is not False:
                    raise SurfaceError(
                        f"after {keycode} navigation-window state is not proven hidden"
                    )
                evidence = {
                    "keycode": keycode,
                    "before_top_resumed": before["top"],
                    "after_top_resumed": after["top"],
                    "expected_before": before_expected,
                    "expected_after": after_expected,
                    "navigation_window_hidden_after": True,
                }
                if recents_poll_observations is not None:
                    evidence["recents_poll_observations"] = recents_poll_observations
                profile_report["key_controls"].append({
                    "keycode": keycode, "status": "captured", "evidence": evidence,
                })
                self._record_navigation_capture(profile, gesture, before, after, evidence)
            except FenceError:
                raise
            except (SurfaceError, QAError) as exc:
                details = {"keycode": keycode}
                if before is not None:
                    details["before_capture"] = before.get("path")
                if after is not None:
                    details["after_capture"] = after.get("path")
                poll_observations = getattr(exc, "poll_observations", None)
                if poll_observations is not None:
                    details["recents_poll_observations"] = list(poll_observations)
                self.record_failure(profile, surface, exc, details=details)
                profile_report["key_controls"].append({
                    "keycode": keycode, "status": "incomplete", "reason": str(exc),
                    **details,
                })
            finally:
                try:
                    self.home()
                except Exception:
                    pass
        self._write_report()

    def find_probe_control_after_scroll(self, labels: Sequence[str]) -> SemanticMatch:
        """Find an owned probe action, scrolling only its fresh native ScrollView."""
        current = self.ui_dump(f"probe-control-{uuid.uuid4().hex}")
        current_window = self.shell("dumpsys", "window", label="probe-scroll-read-window")
        for attempt in range(MAX_PROBE_SCROLL_ATTEMPTS + 1):
            viewport = probe_content_viewport(current, current_window)
            if viewport is None:
                raise SurfaceError("owned probe hierarchy has no inset-safe content viewport")
            match = find_visible_semantic_node(
                current, packages={PACKAGE}, labels=labels, require_clickable=True,
                viewport=viewport,
            )
            if match is not None:
                return match
            if attempt == MAX_PROBE_SCROLL_ATTEMPTS:
                break
            swipe = probe_scroll_swipe(current, current_window)
            before_signature = probe_scroll_signature(current)
            if swipe is None or not before_signature:
                raise SurfaceError(
                    "owned ProbeScrollView is unavailable or has no bounded semantic content"
                )
            self.adb(
                ["shell", "input", "swipe", *(str(value) for value in swipe)],
                label=f"scroll-probe:{'|'.join(labels)}", mutate=True,
            )
            current = self.ui_dump(f"probe-control-after-scroll-{uuid.uuid4().hex}")
            current_window = self.shell("dumpsys", "window", label="probe-scroll-after-window")
            after_signature = probe_scroll_signature(current)
            if not after_signature or after_signature == before_signature:
                raise SurfaceError(
                    "owned ProbeScrollView did not expose a semantic geometry change after scroll"
                )
        raise SurfaceError(f"no current visible enabled clickable probe control for {labels}")

    def _save_permission_reachability_snapshot(
        self, token: str, stage: str, *, attempt: int, swipe_count: int,
        xml: bytes, window: str, activity: str,
        signature: tuple[tuple[str, str, tuple[int, int, int, int], str], ...],
        match: SemanticMatch | None,
    ) -> dict[str, Any]:
        """Persist one fresh permission reachability observation.

        The hierarchy, WindowManager/ActivityManager ownership reads, and PNG
        are intentionally stored as separate files.  They are useful
        before/after evidence for the bounded native scroll, but are never
        advertised as an atomic frame.  Offline tests construct a minimal
        ``GuestQA`` object without an output directory; in that case the
        structured observation is still returned and no device read is
        attempted.
        """
        safe_stage = re.sub(r"[^A-Za-z0-9_.-]+", "_", stage).strip("._") or "snapshot"
        action = dataclasses.asdict(match) if match is not None else None
        activity_record = _current_activity_record(activity)
        scroll_container = find_permission_scroll_container(xml)
        record: dict[str, Any] = {
            "stage": safe_stage,
            "attempt": attempt,
            "swipe_count": swipe_count,
            "boot_id": getattr(self, "boot_id", None),
            "focused_package": focused_package(window),
            "activity_component": (
                activity_record[0] if activity_record is not None else None
            ),
            "scroll_container_bounds": (
                list(scroll_container) if scroll_container is not None else None
            ),
            "scroll_signature_sha256": hashlib.sha256(
                repr(signature).encode("utf-8")
            ).hexdigest(),
            "action": action,
            "action_full_bounds": list(match.bounds) if match is not None else None,
            "files": {},
        }
        output = getattr(self, "output", None)
        if output is None:
            return record

        destination = Path(output) / "permission-reachability" / token
        try:
            # The token is unique per action search; multiple before/after
            # stages intentionally share this directory.
            destination.mkdir(parents=True, exist_ok=True)
            png = self.screenshot()
            validate_png(png)
            xml_path = destination / f"{safe_stage}.xml"
            window_path = destination / f"{safe_stage}.window.txt"
            activity_path = destination / f"{safe_stage}.activity.txt"
            screenshot_path = destination / f"{safe_stage}.png"
            record_path = destination / f"{safe_stage}.json"
            xml_path.write_bytes(xml)
            window_path.write_text(window, encoding="utf-8")
            activity_path.write_text(activity, encoding="utf-8")
            screenshot_path.write_bytes(png)
            record["files"] = {
                "hierarchy": str(xml_path),
                "window": str(window_path),
                "activity": str(activity_path),
                "screenshot": str(screenshot_path),
                "metadata": str(record_path),
            }
            record["screenshot_sha256"] = hashlib.sha256(png).hexdigest()
            atomic_write_json(record_path, record)
        except Exception as exc:
            raise SurfaceError(
                f"permission reachability {safe_stage} evidence could not be saved: {exc}"
            ) from exc
        return record

    def _finish_permission_reachability(self, summary: Mapping[str, Any]) -> None:
        """Retain the last bounded scroll result and expose it in run.json."""
        self._last_permission_reachability = dict(summary)
        report = getattr(self, "report", None)
        if isinstance(report, dict):
            report.setdefault("permission_reachability", []).append(dict(summary))
            self._write_report()

    def find_permission_control_after_scroll(
        self, initial_xml: bytes, labels: Sequence[str],
    ) -> SemanticMatch:
        """Reveal one permission action using only a fresh native ScrollView.

        ``initial_xml`` is accepted for the existing call contract, but it is
        never used to derive input: a high-density dialog can make that dump
        stale before the tap.  Each attempt first fences the exact focused
        PermissionController GrantPermissionsActivity to the installed probe
        UID/package, then reacquires a visible native ScrollView.  After every
        swipe the owner, current boot fence, hierarchy, and scroll geometry
        are reacquired.  A button-sized clipped intersection is not accepted:
        the visible action must meet the native 48dp width and height target
        using the current fenced display density.  At most three gestures are
        sent.
        """
        if not initial_xml:
            raise SurfaceError("permission dialog hierarchy is empty before bounded scroll")

        token = uuid.uuid4().hex
        summary: dict[str, Any] = {
            "id": token,
            "labels": list(labels),
            "max_scrolls": MAX_PERMISSION_SCROLL_ATTEMPTS,
            "swipe_count": 0,
            "status": "incomplete",
            "snapshots": [],
        }
        permission_packages = {item.casefold() for item in PERMISSION_PACKAGES}

        try:
            density = self.permission_action_density()
            minimum_action_px = permission_action_min_px(density)
            summary.update({
                "display_density": density,
                "minimum_action_px": minimum_action_px,
            })
            for attempt in range(MAX_PERMISSION_SCROLL_ATTEMPTS + 1):
                # Establish the current session/boot before reading the owner
                # and hierarchy.  The caller's XML is deliberately ignored.
                self.fence()
                window = self.shell(
                    "dumpsys", "window", label="permission-scroll-read-window",
                )
                activity = self.shell(
                    "dumpsys", "activity", "activities",
                    label="permission-scroll-read-activity",
                )
                current = self.ui_dump(
                    f"permission-control-before-scroll-{uuid.uuid4().hex}"
                )
                expected_uid = getattr(self, "probe_uid", None)
                focused = focused_package(window)
                if (
                    focused is None
                    or focused.casefold() not in permission_packages
                    or not permission_dialog_attributed_to_probe(activity, expected_uid)
                ):
                    raise SurfaceError(
                        "permission scroll attribution changed before deriving the next input"
                    )

                before_signature = permission_scroll_signature(current)
                match = find_visible_permission_action(
                    current, labels=labels, density=density,
                )
                before_snapshot = self._save_permission_reachability_snapshot(
                    token, f"attempt-{attempt:02d}-before", attempt=attempt,
                    swipe_count=int(summary["swipe_count"]), xml=current,
                    window=window, activity=activity, signature=before_signature,
                    match=match,
                )
                summary["snapshots"].append(before_snapshot)
                if match is not None:
                    summary.update({
                        "status": "found", "action": dataclasses.asdict(match),
                        "action_full_bounds": list(match.bounds),
                    })
                    self._finish_permission_reachability(summary)
                    return match
                if attempt == MAX_PERMISSION_SCROLL_ATTEMPTS:
                    raise SurfaceError(
                        f"no current visible enabled permission control for {labels} after "
                        f"{MAX_PERMISSION_SCROLL_ATTEMPTS} bounded scrolls"
                    )
                swipe = permission_scroll_swipe(current)
                if swipe is None or not before_signature:
                    raise SurfaceError(
                        "owned PermissionController ScrollView is unavailable or has no bounded content"
                    )
                self.adb(
                    ["shell", "input", "swipe", *(str(value) for value in swipe)],
                    label=f"scroll-permission:{'|'.join(labels)}", mutate=True,
                )
                summary["swipe_count"] = int(summary["swipe_count"]) + 1

                # Reacquire the owner and hierarchy after dispatch.  No
                # action tap is derived from the pre-swipe XML or a stale
                # ActivityRecord.
                self.fence()
                after_window = self.shell(
                    "dumpsys", "window", label="permission-scroll-after-window",
                )
                after_activity = self.shell(
                    "dumpsys", "activity", "activities",
                    label="permission-scroll-after-activity",
                )
                after_current = self.ui_dump(
                    f"permission-control-after-scroll-{uuid.uuid4().hex}"
                )
                after_focused = focused_package(after_window)
                if (
                    after_focused is None
                    or after_focused.casefold() not in permission_packages
                    or not permission_dialog_attributed_to_probe(after_activity, expected_uid)
                ):
                    raise SurfaceError("permission scroll owner changed after input dispatch")
                after_signature = permission_scroll_signature(after_current)
                after_match = find_visible_permission_action(
                    after_current, labels=labels, density=density,
                )
                after_snapshot = self._save_permission_reachability_snapshot(
                    token, f"attempt-{attempt:02d}-after", attempt=attempt,
                    swipe_count=int(summary["swipe_count"]), xml=after_current,
                    window=after_window, activity=after_activity,
                    signature=after_signature, match=after_match,
                )
                summary["snapshots"].append(after_snapshot)
                if not after_signature or after_signature == before_signature:
                    raise SurfaceError(
                        "PermissionController ScrollView did not expose semantic geometry progress"
                    )
                if after_match is not None:
                    summary.update({
                        "status": "found", "action": dataclasses.asdict(after_match),
                        "action_full_bounds": list(after_match.bounds),
                    })
                    self._finish_permission_reachability(summary)
                    return after_match
            raise SurfaceError(
                f"no current visible enabled permission control for {labels} after "
                f"{MAX_PERMISSION_SCROLL_ATTEMPTS} bounded scrolls"
            )
        except SurfaceError as exc:
            summary["status"] = "incomplete"
            summary["reason"] = str(exc)
            self._finish_permission_reachability(summary)
            raise

    def tap_permission_or_probe(self, xml: bytes, *, labels: Sequence[str],
                                packages: Iterable[str], label: str) -> str:
        package_set = set(packages)
        probe_window: str | None = None
        is_permission = any(
            item.casefold() in {value.casefold() for value in PERMISSION_PACKAGES}
            for item in package_set
        )
        if is_permission:
            # PermissionController input always goes through the fresh native
            # attribution/scroll path, even when a button happened to be
            # visible in the caller's older dump.
            match = self.find_permission_control_after_scroll(xml, labels)
        else:
            match = None
        if PACKAGE.casefold() in {item.casefold() for item in package_set}:
            # launch_probe()'s readiness dump can be one frame old by the time
            # the tap is dispatched, especially after a density/font change.
            # Reacquire the owned hierarchy immediately before deriving input.
            probe_window = self.shell(
                "dumpsys", "window", label="probe-tap-read-window",
            )
            xml = self.ui_dump(f"probe-tap-{uuid.uuid4().hex}")
        if match is None:
            viewport = (
                probe_content_viewport(xml, probe_window)
                if PACKAGE.casefold() in {item.casefold() for item in package_set}
                else xml_viewport(xml)
            )
            if viewport is None:
                raise SurfaceError("owned probe has no inset-safe viewport before tap")
            match = find_visible_semantic_node(
                xml, packages=package_set, labels=labels, require_clickable=True,
                viewport=viewport,
            )
        if match is None and PACKAGE.casefold() in {item.casefold() for item in package_set}:
            match = self.find_probe_control_after_scroll(labels)
        if match is None:
            raise SurfaceError(f"no current visible enabled clickable control for {labels}")
        x, y = (match.bounds[0] + match.bounds[2]) // 2, (match.bounds[1] + match.bounds[3]) // 2
        self.adb(["shell", "input", "tap", str(x), str(y)],
                  label=f"tap-permission:{label}", mutate=True)
        return match.label

    def launch_probe(self, *, edge_navigation: bool = False) -> tuple[bytes, str, Any]:
        # ``am start -n`` may bring an existing task/Activity back to the
        # foreground.  At the high density/font-scale profile that leaves the
        # probe's native ScrollView at its previous offset, so a subsequent
        # bounded upward-only action search can start at the end of the form
        # and skip the requested control entirely.  Force-stop only the
        # run-owned probe before every surface launch to guarantee a fresh
        # ScrollView while preserving app data, permissions, and the existing
        # strict semantic-progress gate.
        self.adb(
            ["shell", "am", "force-stop", PACKAGE],
            label="force-stop-probe", mutate=True,
        )
        start_args = ["shell", "am", "start", "-W", "-n", ACTIVITY]
        start_label = "start-probe"
        if edge_navigation:
            start_args.extend(["--es", EDGE_NAVIGATION_MODE_EXTRA, EDGE_NAVIGATION_MODE_VALUE])
            start_label = "start-probe-edge"
        self.adb(start_args, label=start_label, mutate=True, timeout=20)
        if edge_navigation:
            return self.wait_for_edge_navigation_surface("physical-navigation")
        xml, window, _activity, match = self.wait_for_probe_surface("probe")
        return xml, window, match

    def permission_spec(self) -> SurfaceSpec:
        return SurfaceSpec(frozenset(PERMISSION_PACKAGES), frozenset(PERMISSION_PACKAGES),
                           tuple(PERMISSION_ACTIONS), clickable=True)

    def notification_spec(self, *, media: bool = False) -> SurfaceSpec:
        labels = ("SystemUI media test",) if media else (PROBE_LABEL,)
        return SurfaceSpec(frozenset(SYSTEM_UI_PACKAGES), frozenset(SYSTEM_UI_PACKAGES), labels)

    def capture_recents_current(self, profile: Profile, surface: str = "recents") -> Path:
        """Capture Quickstep Recents with activity and native anchor evidence."""
        xml, window, activity, recents = self.wait_for_recents_surface(surface)
        return self.capture(
            profile, surface, xml, window, match=recents.screenshot,
            activity=activity,
            note=(
                "native Quickstep RecentsActivity matched overview_panel, "
                "task_view_single, and the enabled Screenshot action"
            ),
            evidence={
                "surface_kind": "quickstep_recents",
                "focused_component": recents.focused_component,
                "overview_bounds": recents.overview_bounds,
                "task_bounds": recents.task_bounds,
                "screenshot_action": dataclasses.asdict(recents.screenshot),
            },
        )

    def capture_current(self, profile: Profile, surface: str, spec: SurfaceSpec, note: str = "") -> Path:
        xml, window, match = self.wait_for_surface(spec, surface)
        return self.capture(profile, surface, xml, window, match=match, note=note)

    def wait_for_power_global_actions_surface(
        self, name: str = "power-menu", seconds: float = 10.0,
    ) -> tuple[bytes, str, PowerGlobalActionsMatch]:
        """Wait for the owned Global Actions dialog and native action target."""
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            window = self.shell("dumpsys", "window", label="read-power-menu-window")
            xml = self.ui_dump(f"poll-{name}-{uuid.uuid4().hex}")
            try:
                match = power_global_actions_acceptance(
                    window, xml, density=self.permission_action_density(),
                )
                return xml, window, match
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.35)
        raise SurfaceError(
            f"surface {name} did not reach native Global Actions readiness: {last_reason}"
        )

    def capture_power_menu_current(self, profile: Profile, surface: str = "power-menu") -> Path:
        """Capture Global Actions using its label/ancestor semantic contract."""
        xml, window, match = self.wait_for_power_global_actions_surface(surface)
        return self.capture(
            profile, surface, xml, window, match=match,
            note=(
                "native GlobalActionsDialogLite matched an enabled action label "
                "through its distinct clickable SystemUI ancestor"
            ),
            evidence={
                "surface_kind": "global_actions",
                "focused_window": match.focused_window,
                "root_resource_id": match.root_resource_id,
                "root_bounds": match.root_bounds,
                "action_bounds": match.bounds,
                "label_bounds": match.label_bounds,
                "owner_package": match.owner_package,
                "owner_uid": match.owner_uid,
                "owner_session": match.owner_session,
                "minimum_target_px": match.minimum_target_px,
            },
        )

    def _failure_diagnostic_timeout(self) -> float:
        """Keep failure evidence bounded even when normal commands are long."""
        configured = getattr(self, "timeout", FAILURE_DIAGNOSTIC_TIMEOUT)
        try:
            configured = float(configured)
        except (TypeError, ValueError):
            configured = FAILURE_DIAGNOSTIC_TIMEOUT
        return max(0.5, min(FAILURE_DIAGNOSTIC_TIMEOUT, configured))

    def _capture_failure_diagnostics(self, profile: Profile, surface: str) -> dict[str, Any]:
        """Best-effort evidence for an incomplete native surface.

        These reads are deliberately separate from readiness acceptance.  Each
        read is fenced before and after the command so a session change cannot
        turn a failure artifact into evidence from another guest.  The PNG,
        WindowManager dump, and UiAutomator hierarchy are still separate
        observations; this helper never presents them as an atomic frame.
        """
        safe_surface = re.sub(r"[^A-Za-z0-9_.-]+", "_", surface).strip("._") or "surface"
        diagnostics: dict[str, Any] = {
            "status": "unavailable", "readiness_accepted": False,
            "same_session_fence": False, "fence_checks": 0,
            "files": {}, "errors": [], "commands": {},
        }
        try:
            destination = (
                Path(self.output) / "failure-diagnostics" / profile.name
                / f"{safe_surface}-{uuid.uuid4().hex}"
            )
            destination.mkdir(parents=True, exist_ok=False)
            diagnostics["path"] = str(destination)
        except Exception as exc:
            diagnostics["errors"].append(f"create diagnostic directory: {exc}")
            return diagnostics

        timeout = self._failure_diagnostic_timeout()
        fence_failures = 0

        def fenced_read(name: str, action: Callable[[], Any]) -> Any | None:
            nonlocal fence_failures
            try:
                self.fence()
                diagnostics["fence_checks"] += 1
                value = action()
                self.fence()
                diagnostics["fence_checks"] += 1
                return value
            except Exception as exc:
                fence_failures += 1
                diagnostics["errors"].append(f"{name}: {exc}")
                return None

        def write_text(name: str, value: str) -> None:
            try:
                path = destination / name
                path.write_text(value, encoding="utf-8")
                diagnostics["files"][name] = str(path)
            except Exception as exc:
                diagnostics["errors"].append(f"write {name}: {exc}")

        def write_bytes(name: str, value: bytes) -> None:
            try:
                path = destination / name
                path.write_bytes(value)
                diagnostics["files"][name] = str(path)
            except Exception as exc:
                diagnostics["errors"].append(f"write {name}: {exc}")

        window_result = fenced_read(
            "window dump",
            lambda: self.adb(
                ["shell", "dumpsys", "window"],
                label="failure-read-window", check=False, timeout=timeout,
            ),
        )
        if isinstance(window_result, ADBResult):
            diagnostics["commands"]["window"] = {"returncode": window_result.returncode}
            write_text("window.txt", window_result.stdout)
            if window_result.returncode != 0:
                diagnostics["errors"].append(
                    f"window dump command returned {window_result.returncode}"
                )

        activity_result = fenced_read(
            "activity dump",
            lambda: self.adb(
                ["shell", "dumpsys", "activity", "activities"],
                label="failure-read-activity", check=False, timeout=timeout,
            ),
        )
        if isinstance(activity_result, ADBResult):
            diagnostics["commands"]["activity"] = {"returncode": activity_result.returncode}
            write_text("activity.txt", activity_result.stdout)
            if activity_result.returncode != 0:
                diagnostics["errors"].append(
                    f"activity dump command returned {activity_result.returncode}"
                )

        hierarchy = fenced_read(
            "UiAutomator hierarchy",
            lambda: self.ui_dump(
                f"failure-{safe_surface}-{uuid.uuid4().hex}", timeout=timeout,
            ),
        )
        if isinstance(hierarchy, bytes):
            write_bytes("hierarchy.xml", hierarchy)

        screenshot = fenced_read("PNG screenshot", lambda: self.screenshot(timeout=timeout))
        if isinstance(screenshot, bytes):
            try:
                validate_png(screenshot)
            except Exception as exc:
                diagnostics["errors"].append(f"screenshot validation: {exc}")
            else:
                write_bytes("screenshot.png", screenshot)

        diagnostics["same_session_fence"] = fence_failures == 0 and diagnostics["fence_checks"] > 0
        required_files = {"window.txt", "hierarchy.xml", "screenshot.png"}
        if required_files.issubset(diagnostics["files"]) and not diagnostics["errors"]:
            diagnostics["status"] = "captured"
        elif diagnostics["files"]:
            diagnostics["status"] = "partial"
        diagnostics["completed_at_utc"] = utc_now()
        return diagnostics

    def _permission_dialog_context(self) -> dict[str, Any]:
        """Read minimal ownership evidence before a possible dismiss action."""
        context: dict[str, Any] = {
            "focused_package": None, "focused_permission_controller": False,
            "activity_attributed_to_probe": False, "context_known": False,
            "reason": None,
        }
        try:
            self.fence()
            window_result = self.adb(
                ["shell", "dumpsys", "window"],
                label="permission-cleanup-read-window", check=False,
                timeout=self._failure_diagnostic_timeout(),
            )
            self.fence()
            activity_result = self.adb(
                ["shell", "dumpsys", "activity", "activities"],
                label="permission-cleanup-read-activity", check=False,
                timeout=self._failure_diagnostic_timeout(),
            )
            if window_result.returncode != 0 or activity_result.returncode != 0:
                context["reason"] = "permission cleanup ownership dumps failed"
                return context
            focused = focused_package(window_result.stdout)
            focused_allowed = (
                focused is not None
                and focused.casefold() in {item.casefold() for item in PERMISSION_PACKAGES}
            )
            attributed = permission_dialog_attributed_to_probe(
                activity_result.stdout, getattr(self, "probe_uid", None),
            )
            context.update({
                "focused_package": focused,
                "focused_permission_controller": focused_allowed,
                "activity_attributed_to_probe": attributed,
                "context_known": focused is not None,
            })
            if focused_allowed and attributed:
                context["reason"] = "focused PermissionController attributed to probe UID/package"
            else:
                context["reason"] = (
                    "ownership not proven; no permission Back was sent"
                )
            return context
        except Exception as exc:
            context["reason"] = f"permission cleanup ownership read failed: {exc}"
            return context

    def dismiss_owned_permission_dialog(self) -> dict[str, Any]:
        """Dismiss one owned permission dialog only after exact attribution.

        A PermissionController package alone is insufficient: the focused
        window and the current top GrantPermissionsActivity must both be tied
        to this probe's package and installed UID.  Ambiguous or foreign state
        is left untouched so a later restore can report it honestly.
        """
        initial = self._permission_dialog_context()
        result: dict[str, Any] = {
            "dialog_attributed": bool(
                initial["focused_permission_controller"]
                and initial["activity_attributed_to_probe"]
            ),
            "focused_package": initial.get("focused_package"),
            "back_attempted": False, "dismissed": False,
            "reason": initial.get("reason"),
        }
        if not result["dialog_attributed"]:
            return result

        try:
            self.adb(
                ["shell", "input", "keyevent", "KEYCODE_BACK"],
                label="key-back", mutate=True,
                timeout=self._failure_diagnostic_timeout(),
            )
            result["back_attempted"] = True
        except Exception as exc:
            result["reason"] = f"owned permission dialog Back dispatch failed: {exc}"
            return result

        deadline = time.monotonic() + 2.0
        while time.monotonic() < deadline:
            current = self._permission_dialog_context()
            still_owned = bool(
                current["focused_permission_controller"]
                and current["activity_attributed_to_probe"]
            )
            if (
                current["context_known"]
                and not still_owned
                and current.get("focused_package") is not None
            ):
                result.update({
                    "dismissed": True,
                    "focused_package_after": current.get("focused_package"),
                    "reason": "owned permission dialog dismissed and focus left PermissionController",
                })
                return result
            time.sleep(0.2)
        result["reason"] = "owned permission dialog remained or dismissal could not be verified"
        return result

    def _record_permission_failure(
        self, profile: Profile, surface: str, permission: str, error: Exception,
    ) -> None:
        try:
            current_permission = self.permission_state(permission)
        except Exception as exc:
            current_permission = "unknown"
            permission_state_error = str(exc)
        else:
            permission_state_error = None
        if current_permission.casefold() == "granted":
            self.record_verified_permission_skip(
                profile, surface, permission, current_permission,
            )
        else:
            self.record_failure(
                profile, surface, error,
                details={
                    "permission_state": current_permission,
                    **({"permission_state_error": permission_state_error}
                       if permission_state_error is not None else {}),
                },
            )
        # Capture the failed dialog before cleanup so the diagnostic PNG/XML
        # preserves what the user actually saw.  Only then dismiss a dialog
        # whose current focus and ActivityRecord are both owned by the probe.
        cleanup = self.dismiss_owned_permission_dialog()
        if current_permission.casefold() != "granted":
            row = self.report["surfaces"][-1]
            row.setdefault("details", {})["permission_cleanup"] = cleanup
            self._write_report()
        if cleanup["dialog_attributed"] and not cleanup["dismissed"]:
            raise QAError(
                f"{surface}: owned PermissionController dialog cleanup was not verified; "
                "aborting before another probe launch"
            )

    def _record_permission_action_failure(
        self, profile: Profile, surface: str, permission: str, action: str,
        error: Exception,
    ) -> None:
        """Record a failed dialog action separately from a captured surface.

        At high density the native dialog itself can be captured while its
        action row is below the first viewport.  A later bounded tap failure
        therefore describes dismissal/reachability, not a failed permission
        surface.  Keep the successful capture row intact and record the
        action failure with its reachability snapshots before cleaning up the
        owned dialog.
        """
        try:
            current_permission = self.permission_state(permission)
        except Exception as exc:
            current_permission = "unknown"
            permission_state_error = str(exc)
        else:
            permission_state_error = None
        details: dict[str, Any] = {
            "permission_state": current_permission,
            "action": action,
        }
        if permission_state_error is not None:
            details["permission_state_error"] = permission_state_error
        reachability = getattr(self, "_last_permission_reachability", None)
        if reachability is not None:
            details["permission_reachability"] = dict(reachability)
        action_surface = f"{surface}-dismiss"
        self.record_failure(profile, action_surface, error, details=details)
        cleanup = self.dismiss_owned_permission_dialog()
        row = self.report["surfaces"][-1]
        row.setdefault("details", {})["permission_cleanup"] = cleanup
        self._write_report()
        if cleanup["dialog_attributed"] and not cleanup["dismissed"]:
            raise QAError(
                f"{surface}: owned PermissionController dialog cleanup was not verified; "
                "aborting before another probe launch"
            )

    def _wait_for_permission_action_result(
        self, name: str, permission: str, expected_state: str,
        seconds: float = 5.0,
    ) -> dict[str, Any]:
        """Prove a permission tap changed state and returned to our Activity.

        ``input tap`` returning zero only proves that ADB accepted the input
        command.  The PermissionController may still own focus, or the tap
        may have landed on an unrelated/partially visible element.  Poll the
        permission state and the exact probe ActivityRecord together before
        treating Allow/Deny as a decision.
        """
        deadline, last_reason = time.monotonic() + seconds, ""
        while time.monotonic() < deadline:
            try:
                state = self.permission_state(permission)
                window = self.shell("dumpsys", "window", label=f"{name}-read-window")
                activity = self.shell(
                    "dumpsys", "activity", "activities", label=f"{name}-read-activity",
                )
                probe_main_activity_identity(
                    window, activity, getattr(self, "probe_uid", None),
                )
                if state.casefold() != expected_state.casefold():
                    raise SurfaceError(
                        f"permission action state is {state!r}, expected {expected_state!r}"
                    )
                return {
                    "permission": permission,
                    "expected_state": expected_state,
                    "observed_state": state,
                    "focused_component": focused_component(window),
                    "activity_component": _current_activity_record(activity)[0],
                    "verified": True,
                }
            except SurfaceError as exc:
                last_reason = str(exc)
            time.sleep(0.2)
        raise SurfaceError(
            f"permission action {name} did not produce the expected state and probe focus: "
            f"{last_reason}"
        )

    def run_permission_notification_media(self, profile: Profile) -> None:
        xml, _, _ = self.launch_probe()
        camera_permission = self.permission_state("android.permission.CAMERA")
        if camera_permission.casefold() == "granted":
            self.record_verified_permission_skip(
                profile, "permission-camera", "android.permission.CAMERA", camera_permission,
            )
        else:
            try:
                self.tap_permission_or_probe(
                    xml, labels=("Request camera permission", "Request camera access"),
                    packages={PACKAGE}, label="camera-request",
                )
                permission_xml, permission_window, permission_activity, permission_match = \
                    self.wait_for_permission_surface("permission-camera")
                path = self.capture(profile, "permission-camera", permission_xml, permission_window,
                                    match=permission_match, activity=permission_activity)
                self.record_success(profile, "permission-camera", path)
            except SurfaceError as exc:
                self._record_permission_failure(
                    profile, "permission-camera", "android.permission.CAMERA", exc,
                )
            else:
                try:
                    self.tap_permission_or_probe(
                        permission_xml, labels=("Don't allow", "Don’t allow", "Deny"),
                        packages=PERMISSION_PACKAGES, label="camera-deny",
                    )
                    self._wait_for_permission_action_result(
                        "camera-deny-result", "android.permission.CAMERA", "denied",
                    )
                except SurfaceError as exc:
                    self._record_permission_action_failure(
                        profile, "permission-camera", "android.permission.CAMERA", "deny", exc,
                    )
        self.home()

        xml, _, _ = self.launch_probe()
        try:
            self.tap_permission_or_probe(
                xml, labels=("Post a real Android notification", "Post a notification"),
                packages={PACKAGE}, label="notification-request",
            )
            notification_permission = self.permission_state(
                "android.permission.POST_NOTIFICATIONS"
            )
            if notification_permission.casefold() == "granted":
                self.record_verified_permission_skip(
                    profile, "permission-notification", "android.permission.POST_NOTIFICATIONS",
                    notification_permission,
                )
            else:
                try:
                    permission_xml, permission_window, permission_activity, permission_match = \
                        self.wait_for_permission_surface("permission-notification", seconds=5)
                    path = self.capture(profile, "permission-notification", permission_xml, permission_window,
                                        match=permission_match, activity=permission_activity)
                    self.record_success(profile, "permission-notification", path)
                except SurfaceError as exc:
                    self._record_permission_failure(
                        profile, "permission-notification",
                        "android.permission.POST_NOTIFICATIONS", exc,
                    )
                else:
                    try:
                        self.tap_permission_or_probe(
                            permission_xml, labels=("Allow",), packages=PERMISSION_PACKAGES,
                            label="notification-allow",
                        )
                        self._wait_for_permission_action_result(
                            "notification-allow-result",
                            "android.permission.POST_NOTIFICATIONS", "granted",
                        )
                    except SurfaceError as exc:
                        self._record_permission_action_failure(
                            profile, "permission-notification",
                            "android.permission.POST_NOTIFICATIONS", "allow", exc,
                        )
            self.adb(["shell", "cmd", "statusbar", "expand-notifications"],
                     label="expand-notifications", mutate=True)
            notification_xml, notification_window, notification_match = \
                self.wait_for_notification_surface("notifications-probe")
            path = self.capture(
                profile, "notifications-probe", notification_xml, notification_window,
                match=notification_match,
                note="expanded SystemUI shade matched the probe title and exact owned notification record",
            )
            self.record_success(profile, "notifications-probe", path)
        except SurfaceError as exc:
            self.record_failure(profile, "notifications-probe", exc)
        self.home()

        if not self.grant_notifications_for_media:
            self.record_optional_skip(profile, "media-probe", "media permission flag was not supplied")
            return
        xml, _, _ = self.launch_probe()
        try:
            self.tap_permission_or_probe(
                xml, labels=("Start a real Android media notification", "Start media notification"),
                packages={PACKAGE}, label="media-start",
            )
            if self.permission_state("android.permission.POST_NOTIFICATIONS").casefold() != "granted":
                self.record_optional_skip(
                    profile, "media-probe",
                    "notification permission is not granted; media surface was not dispatched",
                )
                self.home()
                return
            self.adb(["shell", "cmd", "statusbar", "expand-notifications"],
                     label="expand-notifications", mutate=True)
            media_xml, media_window, media_match = self.wait_for_notification_surface(
                "media-probe", media=True,
            )
            media_native = media_carousel_acceptance(media_window, media_xml)
            path = self.capture(
                profile, "media-probe", media_xml, media_window, match=media_match,
                note="expanded SystemUI shade matched the media title, exact owned notification record, and MediaSession",
                evidence={
                    "surface_kind": "aosp_media_carousel",
                    "media_carousel": dataclasses.asdict(media_native),
                    "owned_notification_id": "4102",
                    "owned_media_session_tag": MEDIA_SESSION_TAG,
                },
            )
            self.record_success(profile, "media-probe", path)
        except SurfaceError as exc:
            self.record_failure(profile, "media-probe", exc)
        self.home()

    def run_profile(self, profile: Profile) -> None:
        self.set_profile(profile)
        # Home is the first semantic surface after applying a profile.  Keep
        # its failure diagnosable before propagating the fatal error; otherwise
        # a failed initial handshake bypasses record_failure() and leaves no
        # final XML/window pair for distinguishing a transient layout from a
        # parser or package mismatch.
        try:
            self.home()
        except SurfaceError as exc:
            self.record_failure(profile, "home", exc)
            raise
        if self.check_physical_navigation:
            self.run_physical_navigation(profile)
        try:
            path = self.capture_current(
                profile, "home", HOME_SURFACE_SPEC,
                note="home anchor",
            )
            self.record_success(profile, "home", path)
        except SurfaceError as exc:
            self.record_failure(profile, "home", exc)

        try:
            self.adb(["shell", "cmd", "statusbar", "expand-notifications"],
                     label="expand-notifications", mutate=True)
            stack_xml, stack_window, stack = self.wait_for_notification_stack(
                "visible-notification-stack"
            )
            path = self.capture(
                profile, "visible-notification-stack", stack_xml, stack_window,
                note=(
                    "visible native SystemUI notification_stack_scroller; existing rows "
                    "are accepted as guest-owned content"
                ),
                evidence={
                    "surface_kind": "aosp_notification_stack",
                    "focused_package": stack.focused_package,
                    "stack_bounds": stack.stack_bounds,
                    "visible_row_bounds": stack.visible_row_bounds,
                    "baseline_inventory": self.baseline_notification_inventory,
                },
            )
            self.record_success(profile, "visible-notification-stack", path)
            baseline_status = self.baseline_notification_inventory.get("status")
            if baseline_status == "empty":
                empty_xml, empty_window, empty_match = self.wait_for_notification_empty(
                    "visible-notification-stack-empty"
                )
                empty_path = self.capture(
                    profile, "visible-notification-stack-empty", empty_xml, empty_window,
                    note=(
                        "baseline notification inventory was empty and the native "
                        "notification_stack_scroller contained no visible rows"
                    ),
                    evidence={
                        "surface_kind": "aosp_notification_stack_empty",
                        "stack": dataclasses.asdict(empty_match),
                        "baseline_inventory": self.baseline_notification_inventory,
                    },
                )
                self.record_success(profile, "visible-notification-stack-empty", empty_path)
            elif baseline_status == "nonempty":
                self.record_skipped(
                    profile, "visible-notification-stack-empty",
                    "baseline notification inventory was non-empty; empty-state capture is not applicable and no notification was cleared",
                    details={"baseline_inventory": self.baseline_notification_inventory},
                )
            else:
                self.record_failure(
                    profile, "visible-notification-stack-empty",
                    SurfaceError(
                        "baseline notification inventory was unavailable; empty-state applicability could not be proven"
                    ),
                    details={"baseline_inventory": self.baseline_notification_inventory},
                )
        except SurfaceError as exc:
            self.record_failure(profile, "visible-notification-stack", exc)
        finally:
            self.back()
            self.home()

        self.run_permission_notification_media(profile)

        self.home()
        try:
            path = self.capture_volume_with_bounded_rekey(profile)
            self.record_success(profile, "volume-up", path)
        except SurfaceError as exc:
            self.record_failure(profile, "volume-up", exc)
        finally:
            self.back()
            self.home()

        self.home()
        try:
            self.adb(["shell", "input", "keyevent", "KEYCODE_APP_SWITCH"],
                     label="key-app-switch", mutate=True)
            path = self.capture_recents_current(profile, "recents")
            self.record_success(profile, "recents", path)
        except SurfaceError as exc:
            self.record_failure(profile, "recents", exc)
        finally:
            self.home()

        if self.restore_state and self.restore_state.interactive:
            try:
                self.adb(["shell", "input", "keyevent", "KEYCODE_POWER"],
                         label="key-power", mutate=True)
                self.wait_for_interactive(False)
                self.adb(["shell", "input", "keyevent", "KEYCODE_POWER"],
                         label="key-power", mutate=True)
                keyguard_xml, keyguard_window, keyguard_activity, keyguard_match = \
                    self.wait_for_keyguard_surface("keyguard")
                path = self.capture(
                    profile, "keyguard", keyguard_xml, keyguard_window,
                    match=keyguard_match, activity=keyguard_activity,
                    note="awake native keyguard after bounded global off/on transition",
                )
                self.record_success(profile, "keyguard", path)
            except SurfaceError as exc:
                self.record_failure(profile, "keyguard", exc)
            finally:
                self.ensure_interactive(self.restore_state.interactive)
                self.home()
        else:
            self.record_failure(profile, "keyguard", SurfaceError("baseline interactive state was unknown/false"))

        policy_read_error: Exception | None = None
        try:
            policy_dump = self.shell("dumpsys", "window", label="read-power-menu-policy")
        except Exception as exc:
            policy_read_error = exc
            policy_dump = ""
        policy = parse_long_press_power_behavior(policy_dump)
        if policy_read_error is not None:
            self.record_failure(profile, "power-menu", policy_read_error)
        elif policy is None:
            self.record_failure(
                profile, "power-menu",
                SurfaceError("effective long-press power policy is unavailable or contradictory; no long-press dispatched"),
            )
        elif policy != "LONG_PRESS_POWER_GLOBAL_ACTIONS":
            self.record_skipped(
                profile, "power-menu",
                f"unsupported long-press power policy {policy}; no power-menu input was dispatched",
                details={"long_press_power_behavior": policy},
            )
        else:
            try:
                self.adb(["shell", "input", "keyevent", "--longpress", "KEYCODE_POWER"],
                         label="key-power-menu", mutate=True)
                path = self.capture_power_menu_current(profile)
                self.record_success(profile, "power-menu", path)
            except SurfaceError as exc:
                self.record_failure(profile, "power-menu", exc)
            finally:
                self.back()
                self.home()

    def record_success(self, profile: Profile, surface: str, path: Path) -> None:
        self.report["surfaces"].append({
            "profile": profile.name, "surface": surface, "status": "captured",
            "path": str(path), "recorded_at_utc": utc_now(),
        })
        self._write_report()

    def record_failure(
        self, profile: Profile, surface: str, error: Exception,
        *, details: Mapping[str, Any] | None = None,
    ) -> None:
        diagnostics = self._capture_failure_diagnostics(profile, surface)
        row: dict[str, Any] = {
            "profile": profile.name, "surface": surface, "status": "incomplete",
            "readiness_accepted": False,
            "reason": str(error), "recorded_at_utc": utc_now(),
            "failure_diagnostics": diagnostics,
        }
        if details is not None:
            row["details"] = dict(details)
        self.report["surfaces"].append(row)
        self._write_report()

    def record_verified_permission_skip(
        self, profile: Profile, surface: str, permission: str, state: str,
    ) -> None:
        """Record why no native permission dialog was captured.

        A pre-granted permission is a valid runtime state, but it is not a
        captured permission surface.  Keep that distinction explicit instead
        of silently swallowing the missing dialog.
        """
        self.report["surfaces"].append({
            "profile": profile.name, "surface": surface, "status": "incomplete",
            "reason": "verified_already_granted_skip: permission dialog was not applicable",
            "verification": {
                "verified": True, "permission": permission, "state": state.strip().lower(),
            },
            "recorded_at_utc": utc_now(),
        })
        self._write_report()

    def record_optional_skip(self, profile: Profile, surface: str, reason: str) -> None:
        self.report["surfaces"].append({
            "profile": profile.name, "surface": surface, "status": "skipped_optional",
            "reason": reason, "recorded_at_utc": utc_now(),
        })
        self._write_report()

    def record_skipped(
        self, profile: Profile, surface: str, reason: str,
        *, details: Mapping[str, Any] | None = None,
    ) -> None:
        """Record an inapplicable native surface without claiming capture."""
        row: dict[str, Any] = {
            "profile": profile.name, "surface": surface, "status": "skipped",
            "readiness_accepted": False, "reason": reason,
            "recorded_at_utc": utc_now(),
        }
        if details is not None:
            row["details"] = dict(details)
        self.report["surfaces"].append(row)
        self._write_report()

    def wait_process_gone(self) -> None:
        deadline = time.monotonic() + 10.0
        while time.monotonic() < deadline:
            pid = self.shell("pidof", PACKAGE, label="read-probe-process", check=False).strip()
            if not pid:
                return
            time.sleep(0.35)
        raise QAError("probe process did not disappear after force-stop")

    def verify_owned_state_gone(self) -> dict[str, bool]:
        notification_result = self.adb(
            ["shell", "dumpsys", "notification", "--noredact"],
            label="verify-notifications-clean", check=False,
        )
        media_result = self.adb(
            ["shell", "dumpsys", "media_session"],
            label="verify-media-session-clean", check=False,
        )
        notifications = notification_result.stdout
        media = media_result.stdout
        package_absent = not self.package_state()["installed"]
        return {
            "package_absent": package_absent,
            "notifications_no_owned_records": notification_result.returncode == 0 and owned_notification_state_clean(notifications),
            "media_session_released": media_result.returncode == 0 and owned_media_session_clean(media),
        }

    def restore_setting(self, namespace: str, key: str, value: str | None, label: str) -> None:
        if value is None:
            self.adb(["shell", "settings", "delete", namespace, key], label=label, mutate=True)
        else:
            self.adb(["shell", "settings", "put", namespace, key, value], label=label, mutate=True)

    def verify_baseline(self) -> list[str]:
        if self.restore_state is None:
            return ["baseline was never captured"]
        state, errors = self.restore_state, []
        override, physical = parse_density(self.shell("wm", "density", label="verify-density"))
        if override != state.density_override or physical != state.physical_density:
            errors.append("density baseline mismatch")
        font = normal_setting(self.shell("settings", "get", "system", "font_scale", label="verify-font-scale"))
        if effective_float(font) != effective_float(state.font_scale):
            errors.append("font scale baseline mismatch")
        night = normal_setting(self.shell("settings", "get", "secure", "ui_night_mode", label="verify-night-mode"))
        if night != state.night_mode:
            errors.append("night mode baseline mismatch")
        locales = normal_setting(self.shell("settings", "get", "system", "system_locales", label="verify-system-locales"))
        if locales != state.system_locales:
            errors.append("system locales baseline mismatch")
        interactive = parse_interactive(self.shell("dumpsys", "power", label="verify-power"))
        if interactive != state.interactive:
            errors.append("interactive baseline mismatch")
        return errors

    def restore(self) -> bool:
        state = self.restore_state
        if state is None:
            self.report["restore"] = {"status": "not_started", "errors": []}
            self._write_report()
            return True
        errors: list[str] = []
        blocked = False
        had_mutations = self.mutation_started
        if not had_mutations:
            self.report["restore"] = {
                "status": "restored", "errors": [], "completed_at_utc": utc_now(),
                "original": restore_state_json(state),
                "note": "no guest mutation was issued before the run failed",
            }
            self._write_report()
            return True
        try:
            self.fence()
        except FenceError as exc:
            self.report["restore"] = {"status": "blocked_session_fence", "errors": [str(exc)],
                                      "original": restore_state_json(state)}
            self._write_report()
            return False

        def attempt(label: str, action: Callable[[], None]) -> bool:
            nonlocal blocked
            if blocked:
                return False
            try:
                action()
                return True
            except FenceError as exc:
                blocked = True
                errors.append(f"{label}: session fence blocked further mutation: {exc}")
                return False
            except Exception as exc:
                errors.append(f"{label}: {exc}")
                return False

        cleanup_blocked = False
        if state.install_attempted and not state.installed_by_run:
            try:
                self.reconcile_install_attempt()
            except Exception as exc:
                cleanup_blocked = True
                errors.append(f"reconcile install outcome: {exc}; probe cleanup is blocked")
        if state.installed_by_run and not cleanup_blocked:
            stopped = attempt("force-stop probe", lambda: self.adb(
                ["shell", "am", "force-stop", PACKAGE], label="force-stop-probe", mutate=True))
            process_gone = stopped and attempt("wait probe process gone", self.wait_process_gone)
            if process_gone:
                attempt("uninstall probe", lambda: self.adb(
                    ["uninstall", PACKAGE], label="uninstall-probe", mutate=True))
                attempt("verify probe owned state gone", lambda: self._require_owned_state_gone())
            else:
                errors.append("uninstall probe: skipped because force-stop process fence failed")
        if state.density_override is None:
            attempt("density restore", lambda: self.adb(
                ["shell", "wm", "density", "reset"], label="density-restore", mutate=True))
        else:
            attempt("density restore", lambda: self.adb(
                ["shell", "wm", "density", str(state.density_override)],
                label="density-restore", mutate=True))
        attempt("font scale restore", lambda: self.restore_setting(
            "system", "font_scale", state.font_scale, "font-scale-restore"))
        attempt("night mode restore", lambda: self.restore_setting(
            "secure", "ui_night_mode", state.night_mode, "night-mode-restore"))
        attempt("system locales restore", lambda: self.restore_setting(
            "system", "system_locales", state.system_locales, "locale-restore"))

        def restore_interactive() -> None:
            current = parse_interactive(self.shell("dumpsys", "power", label="read-current-power"))
            if current is None:
                raise QAError("current interactive state is unknown")
            if current != state.interactive:
                self.adb(["shell", "input", "keyevent", "KEYCODE_POWER"],
                         label="key-power", mutate=True)
                deadline = time.monotonic() + 5.0
                while time.monotonic() < deadline:
                    if parse_interactive(self.shell("dumpsys", "power", label="read-restored-power")) == state.interactive:
                        return
                    time.sleep(0.25)
                raise QAError("interactive state did not restore")
        attempt("interactive restore", restore_interactive)

        if not blocked:
            attempt("restore Home", self.home)
            attempt("remove owned remote XML", lambda: self.adb(
                ["shell", "rm", "-rf", self.remote_prefix], label="rm-remote", mutate=True))
            attempt("verify owned remote XML removed", self.verify_remote_removed)
            try:
                errors.extend(self.verify_baseline())
                self.fence()
            except FenceError as exc:
                blocked = True
                errors.append(f"final restore fence: {exc}")
            except Exception as exc:
                errors.append(f"final baseline verification: {exc}")
        state.restore_errors = errors
        owned = getattr(self, "_owned_state", None)
        self.report["restore"] = {
            "status": "blocked_session_fence" if blocked else ("restored" if not errors else "failed"),
            "errors": errors, "completed_at_utc": utc_now(),
            "owned_state": owned, "original": restore_state_json(state),
        }
        self._write_report()
        return self.report["restore"]["status"] == "restored"

    def _require_owned_state_gone(self) -> None:
        owned = self.verify_owned_state_gone()
        self._owned_state = owned
        if not all(owned.values()):
            raise QAError(f"owned guest state remains: {owned}")

    def verify_remote_removed(self) -> None:
        result = self.adb(["shell", "test", "!", "-e", self.remote_prefix],
                           label="verify-remote-removed", check=False)
        if result.returncode != 0:
            raise QAError("owned remote XML prefix still exists")

    def run(self) -> None:
        self.report["status"] = "running"
        self._write_report()
        try:
            self.ready()
            self.save_baseline()
            self.ensure_package()
            self.report["package"] = restore_state_json(self.restore_state) if self.restore_state else {}
            self._write_report()
            for profile in self.profiles:
                self.report["active_profile"] = profile.name
                self._write_report()
                self.run_profile(profile)
            incomplete = any(row.get("status") == "incomplete" for row in self.report["surfaces"])
            self.report["status"] = "completed_with_incomplete_surfaces" if incomplete else "completed"
        except FenceError as exc:
            self.report["status"], self.report["fatal_error"] = "blocked_session_fence", str(exc)
        except Exception as exc:
            self.report["status"], self.report["fatal_error"] = "failed", str(exc)
        finally:
            try:
                restore_ok = self.restore()
            except Exception as exc:
                restore_ok = False
                self.report["restore"] = {
                    "status": "failed", "errors": [f"unhandled restore failure: {exc}"],
                }
            self.report["exit_code"] = final_exit_code(
                self.report["status"], self.report["restore"].get("status", "failed"))
            self.report["finished_at_utc"] = utc_now()
            self._write_report()
            self._restore_ok = restore_ok


def preflight(session_path: Path, artifact_receipt: Path, output: Path) -> None:
    output = prepare_output_directory(output)
    binding = load_session(session_path)
    command = verify_process(binding)
    discovery = verify_discovery(binding)
    receipt = load_artifact_receipt(artifact_receipt)
    result = {
        "schema": "meomeo.guest-systemui-surface-qa-preflight.v2",
        "status": "ready_for_owner_run", "created_at_utc": utc_now(),
        "session": binding.identity(), "process_command_prefix": command[:400],
        "discovery": discovery, "artifact_receipt": receipt["_receipt_path"],
        "artifact": receipt["artifact"], "mutations_performed": [],
        "limits": [
            "Preflight is host-only: it does not use ADB, install the APK, mutate settings, or capture UI.",
            "The run must repeat the full process/discovery/boot fence before the first mutation.",
        ],
    }
    atomic_write_json(output / "preflight.json", result)
    print(json.dumps(result, indent=2))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    for name in ("preflight", "run"):
        command = sub.add_parser(name)
        command.add_argument("--session", type=Path, required=True)
        command.add_argument("--artifact-receipt", type=Path, required=True)
        command.add_argument("--output", type=Path, required=True)
        command.add_argument("--timeout", type=float, default=25.0)
        if name == "run":
            command.add_argument(
                "--profile", dest="profile_names", action="append",
                choices=tuple(PROFILE_BY_NAME), metavar="PROFILE",
                help=(
                    "run only this named density/font profile; repeat to select "
                    "multiple profiles (default: all profiles)"
                ),
            )
            command.add_argument("--grant-notifications-for-media", action="store_true",
                                 help="allow notification permission for the optional media surface")
            command.add_argument(
                "--check-physical-navigation", action="store_true",
                help=(
                    "capture bounded bottom/left/right edge swipes and separate "
                    "host-key navigation transitions on the owned probe; physical "
                    "trackpad input remains unverified"
                ),
            )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.command == "preflight":
        preflight(args.session, args.artifact_receipt, args.output)
        return 0
    try:
        profiles = select_profiles(args.profile_names)
    except QAError as exc:
        parser.error(str(exc))
    output = prepare_output_directory(args.output)
    binding = load_session(args.session)
    receipt = load_artifact_receipt(args.artifact_receipt)
    runner = GuestQA(binding, receipt, output, timeout=args.timeout,
                     grant_notifications_for_media=args.grant_notifications_for_media,
                     profiles=profiles,
                     check_physical_navigation=args.check_physical_navigation)
    runner.run()
    return int(runner.report.get("exit_code", 1))


if __name__ == "__main__":
    raise SystemExit(main())
