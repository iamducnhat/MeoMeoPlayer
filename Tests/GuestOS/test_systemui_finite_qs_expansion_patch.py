from __future__ import annotations

import hashlib
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
HELPER = ROOT / "GuestOS/systemui/apply-finite-qs-expansion-patch.py"
PATCH = ROOT / "GuestOS/systemui/patches/android-16.0.0_r4-finite-qs-expansion.patch"
PROVENANCE = ROOT / "GuestOS/systemui/provenance/android-16.0.0_r4-finite-qs-expansion.json"
FIXTURE = (
    ROOT
    / "Tests/GuestOS/fixtures/QuickSettingsControllerImpl.android-16.0.0_r4.java"
)
LEGACY_DIR = ROOT / "Tests/GuestOS/fixtures/finite-qs-v25-legacy"
LEGACY_PATCH = LEGACY_DIR / "android-16.0.0_r4-finite-qs-expansion.patch"
LEGACY_PROVENANCE = LEGACY_DIR / "android-16.0.0_r4-finite-qs-expansion.json"
LEGACY_AFTER_FIXTURE = (
    LEGACY_DIR / "QuickSettingsControllerImpl.android-16.0.0_r4.v25-after.java"
)
V26_DIR = ROOT / "Tests/GuestOS/fixtures/finite-qs-v26-legacy"
V26_PATCH = V26_DIR / "android-16.0.0_r4-finite-qs-expansion.patch"
V26_PROVENANCE = V26_DIR / "android-16.0.0_r4-finite-qs-expansion.json"
V26_AFTER_FIXTURE = V26_DIR / "QuickSettingsControllerImpl.android-16.0.0_r4.v26-after.java"


def load_helper():
    spec = importlib.util.spec_from_file_location("systemui_finite_qs_expansion", HELPER)
    if spec is None or spec.loader is None:
        raise RuntimeError("could not load the finite QS expansion patch helper")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(project: Path, *args: str) -> str:
    return subprocess.check_output(
        ["git", "-C", str(project), *args], text=True
    ).strip()


def make_fixture(
    module, directory: Path, source_bytes: bytes | None = None
) -> tuple[Path, Path, str]:
    project = directory / "frameworks/base"
    source = project / module.SOURCE_FILE
    source.parent.mkdir(parents=True)
    source.write_bytes(source_bytes if source_bytes is not None else FIXTURE.read_bytes())
    subprocess.run(["git", "-C", str(project), "init", "-q"], check=True)
    subprocess.run(
        ["git", "-C", str(project), "config", "user.email", "test@example.invalid"],
        check=True,
    )
    subprocess.run(
        ["git", "-C", str(project), "config", "user.name", "Finite QS Test"],
        check=True,
    )
    subprocess.run(["git", "-C", str(project), "add", str(module.SOURCE_FILE)], check=True)
    subprocess.run(
        ["git", "-C", str(project), "commit", "-q", "-m", "pinned-aosp-r4-fixture"],
        check=True,
    )
    return project, source, git(project, "rev-parse", "HEAD")


class SystemUIFiniteQSExpansionPatchTests(unittest.TestCase):
    def test_patch_and_pristine_fixture_are_pinned(self) -> None:
        helper = load_helper()
        self.assertEqual(hashlib.sha256(PATCH.read_bytes()).hexdigest(), helper.PATCH_SHA256)
        self.assertEqual(hashlib.sha256(FIXTURE.read_bytes()).hexdigest(), helper.SOURCE_BEFORE_SHA256)
        patch_text = PATCH.read_text(encoding="utf-8")
        self.assertIn("+        final float expansionRange = mMaxExpansionHeight - mMinExpansionHeight;", patch_text)
        self.assertIn("+        if (expansionRange <= 0.0f) {", patch_text)
        self.assertIn("+        boolean zeroLengthExpansionRange = maxHeight - minHeight <= 0;", patch_text)
        self.assertIn("+        boolean zeroLengthQsExpanded = zeroLengthExpansionRange && maxHeight > 0", patch_text)
        self.assertIn("+            boolean zeroLengthQsExpanded = mMaxExpansionHeight > 0", patch_text)
        self.assertIn("+                    && (mShadeExpandedFraction >= 1.0f || isExpandImmediate())", patch_text)
        self.assertIn("+            return zeroLengthQsExpanded ? 1.0f : 0.0f;", patch_text)
        self.assertIn("+        final boolean requestedHeightChanged = mExpansionHeight != height;", patch_text)
        self.assertIn("+        if (!requestedHeightChanged && !stateChanged) {", patch_text)
        self.assertIn("+            return;", patch_text)
        self.assertIn("-                1f, (mExpansionHeight - mMinExpansionHeight) / (mMaxExpansionHeight", patch_text)
        self.assertIn("+        return Math.min(1f, (mExpansionHeight - mMinExpansionHeight) / expansionRange);", patch_text)
        self.assertIn("+        if (Float.isNaN(height) || Float.isInfinite(height)) {", patch_text)
        self.assertIn("+        if (Float.isNaN(mExpansionHeight) || Float.isInfinite(mExpansionHeight)) {", patch_text)
        self.assertIn("+                            ? minHeight : mExpansionHeight);", patch_text)
        fixture_text = FIXTURE.read_text(encoding="utf-8")
        compute_start = fixture_text.index("float computeExpansionFraction()")
        self.assertLess(
            fixture_text.index("if (mAnimatingHiddenFromCollapsed)", compute_start),
            fixture_text.index("return Math.min(", compute_start),
        )
        helper.validate_unified_patch_hunks(PATCH)

    def test_provenance_pins_receipt_contract(self) -> None:
        helper = load_helper()
        record = json.loads(PROVENANCE.read_text(encoding="utf-8"))
        self.assertEqual(record["patch"]["sha256"], helper.PATCH_SHA256)
        self.assertEqual(record["helper"]["path"], "GuestOS/systemui/apply-finite-qs-expansion-patch.py")
        self.assertEqual(
            record["helper"]["sha256"], hashlib.sha256(HELPER.read_bytes()).hexdigest()
        )
        self.assertEqual(record["source_file"]["blob_sha1"], helper.SOURCE_BLOB_SHA1)
        self.assertEqual(record["source_file"]["before_sha256"], helper.SOURCE_BEFORE_SHA256)
        self.assertEqual(record["source_file"]["after_sha256"], helper.SOURCE_AFTER_SHA256)
        self.assertEqual(record["contract"], helper.EXPANSION_CONTRACT)
        self.assertEqual(record["migration"]["legacy_source_after_sha256"], helper.LEGACY_SOURCE_AFTER_SHA256)
        self.assertEqual(record["migration"]["patch_sha256"], helper.MIGRATION_PATCH_SHA256)
        self.assertTrue(record["migration"]["strict"])
        self.assertEqual(record["receipt_contract"]["schema"], helper.REPORT_SCHEMA)
        self.assertEqual(record["receipt_contract"]["source_inventory_roles"], helper.SOURCE_INVENTORY_ROLES)
        self.assertFalse(record["runtime_verified"])

    def test_real_isolated_java_state_and_fraction_harness(self) -> None:
        if shutil.which("javac") is None or shutil.which("java") is None:
            self.skipTest("Java toolchain is unavailable")
        helper = load_helper()

        def extract_method(source_text: str, signature: str) -> str:
            start = source_text.index(signature)
            opening = source_text.index("{", start)
            depth = 0
            for index in range(opening, len(source_text)):
                if source_text[index] == "{":
                    depth += 1
                elif source_text[index] == "}":
                    depth -= 1
                    if depth == 0:
                        return source_text[start : index + 1]
            raise AssertionError(f"unterminated Java method: {signature}")

        # Build the harness from the exact postimage produced by the reviewed
        # unified patch.  The test therefore compiles the source methods that
        # the AOSP helper will apply, rather than a second Python/Java model.
        with tempfile.TemporaryDirectory(prefix="finite-qs-source-") as raw:
            aosp_root = Path(raw)
            source_path = aosp_root / "frameworks/base" / helper.SOURCE_FILE
            source_path.parent.mkdir(parents=True)
            source_path.write_bytes(FIXTURE.read_bytes())
            subprocess.run(
                [
                    "patch",
                    "--batch",
                    "--forward",
                    "--fuzz=0",
                    "--no-backup-if-mismatch",
                    "-p1",
                    "-d",
                    str(aosp_root),
                ],
                input=PATCH.read_bytes(),
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
            )
            patched_source = source_path.read_text(encoding="utf-8")
            self.assertEqual(
                hashlib.sha256(patched_source.encode("utf-8")).hexdigest(),
                helper.SOURCE_AFTER_SHA256,
            )
            set_expansion_height = extract_method(
                patched_source, "void setExpansionHeight(float height)"
            )
            compute_expansion_fraction = extract_method(
                patched_source, "float computeExpansionFraction()"
            )
            update_expansion = extract_method(patched_source, "void updateExpansion()")
            set_clipping_bounds = extract_method(
                patched_source, "void setClippingBounds()"
            )

        self.assertIn(
            "final boolean requestedHeightChanged = mExpansionHeight != height;",
            set_expansion_height,
        )
        self.assertLess(
            set_expansion_height.index("requestedHeightChanged"),
            set_expansion_height.index("height = Math.min"),
        )
        self.assertIn(
            "boolean zeroLengthQsExpanded = zeroLengthExpansionRange && maxHeight > 0",
            set_expansion_height,
        )
        self.assertIn(
            "if (Float.isNaN(height) || Float.isInfinite(height))",
            set_expansion_height,
        )
        self.assertIn(
            "Float.isNaN(mExpansionHeight) || Float.isInfinite(mExpansionHeight)",
            set_expansion_height,
        )
        self.assertIn(
            "final float expansionRange = mMaxExpansionHeight - mMinExpansionHeight;",
            compute_expansion_fraction,
        )
        self.assertIn(
            "boolean zeroLengthQsExpanded = mMaxExpansionHeight > 0",
            compute_expansion_fraction,
        )
        self.assertIn(
            "return zeroLengthQsExpanded ? 1.0f : 0.0f;",
            compute_expansion_fraction,
        )
        self.assertIn(
            "if (Float.isNaN(mExpansionHeight) || Float.isInfinite(mExpansionHeight))",
            compute_expansion_fraction,
        )
        self.assertIn(
            "final float qsExpansionFraction = computeExpansionFraction();",
            update_expansion,
        )
        self.assertIn(
            "mNotificationStackScrollLayoutController.setQsExpansionFraction(\n                        qsExpansionFraction);",
            update_expansion,
        )
        self.assertIn(
            "float qsExpansionFraction = computeExpansionFraction();",
            set_clipping_bounds,
        )
        self.assertIn(
            "final boolean qsVisible = qsExpansionFraction > 0;",
            set_clipping_bounds,
        )

        source = f"""
public final class FiniteExpansionHarness {{
    private interface ExpansionHeightListener {{
        void onQsSetExpansionHeightCalled(boolean fullyExpanded);
    }}

    private static final class State {{
        private boolean mExpanded;
        private boolean mFullyExpanded;
        private float mExpansionHeight;
        private int mMinExpansionHeight;
        private int mMaxExpansionHeight;
        private float mShadeExpandedFraction;
        private float mShadeExpandedHeight;
        private final boolean mExpandImmediate;
        private final boolean mAnimatingHiddenFromCollapsed;
        private final boolean mAnimatorExpand;
        private final boolean mAnimating;
        private final boolean mStackScrollerOverscrolling;
        private final boolean mDozing;
        private int updateCount;
        private int listenerCount;
        private final ExpansionHeightListener mExpansionHeightListener =
                fullyExpanded -> listenerCount++;

        State(float expansionHeight, boolean expanded, boolean fullyExpanded,
                int minExpansionHeight, int maxExpansionHeight,
                float shadeExpandedFraction, float shadeExpandedHeight,
                boolean expandImmediate, boolean hidden,
                boolean animatorExpand, boolean animating,
                boolean overscrolling, boolean dozing) {{
            mExpansionHeight = expansionHeight;
            mExpanded = expanded;
            mFullyExpanded = fullyExpanded;
            mMinExpansionHeight = minExpansionHeight;
            mMaxExpansionHeight = maxExpansionHeight;
            mShadeExpandedFraction = shadeExpandedFraction;
            mShadeExpandedHeight = shadeExpandedHeight;
            mExpandImmediate = expandImmediate;
            mAnimatingHiddenFromCollapsed = hidden;
            mAnimatorExpand = animatorExpand;
            mAnimating = animating;
            mStackScrollerOverscrolling = overscrolling;
            mDozing = dozing;
        }}

        int getMinExpansionHeight() {{
            return mMinExpansionHeight;
        }}

        int getMaxExpansionHeight() {{
            return mMaxExpansionHeight;
        }}

        boolean getExpanded() {{
            return mExpanded;
        }}

        boolean getFullyExpanded() {{
            return mFullyExpanded;
        }}

        void resize(int minHeight, int maxHeight) {{
            mMinExpansionHeight = minHeight;
            mMaxExpansionHeight = maxHeight;
        }}

        boolean isExpandImmediate() {{
            return mExpandImmediate;
        }}

        void setExpanded(boolean expanded) {{
            mExpanded = expanded;
        }}

        void updateExpansion() {{
            updateCount++;
        }}

        {set_expansion_height}

        {compute_expansion_fraction}
    }}

    public static void main(String[] args) {{
        State closed = new State(836f, false, false, 836, 836, 0f, 0f,
                false, false, false, false, false, false);
        closed.setExpansionHeight(836f);
        System.out.println("closed=" + closed.computeExpansionFraction()
                + ":" + closed.mExpanded + ":" + closed.mFullyExpanded);

        State qqs = new State(836f, false, false, 836, 836, 0.35f, 400f,
                false, false, false, false, false, false);
        qqs.setExpansionHeight(836f);
        System.out.println("qqs=" + qqs.computeExpansionFraction()
                + ":" + qqs.mExpanded + ":" + qqs.mFullyExpanded);
        qqs.mShadeExpandedFraction = 1f;
        qqs.mShadeExpandedHeight = 964f;
        qqs.setExpansionHeight(836f);
        System.out.println("qqs_full_transition=" + qqs.mExpanded + ":"
                + qqs.mFullyExpanded + ":" + qqs.updateCount + ":"
                + qqs.listenerCount);

        State qqsCollapse = new State(836f, true, true, 836, 836,
                0.35f, 400f, false, false, false, false, false, false);
        qqsCollapse.setExpansionHeight(836f);
        System.out.println("qqs_collapse=" + qqsCollapse.mExpanded + ":"
                + qqsCollapse.mFullyExpanded);

        State zeroMax = new State(0f, false, false, 0, 0, 1f, 964f,
                false, false, false, false, false, false);
        zeroMax.setExpansionHeight(0f);
        System.out.println("zero_max=" + zeroMax.computeExpansionFraction()
                + ":" + zeroMax.mExpanded + ":" + zeroMax.mFullyExpanded);

        State full = new State(836f, false, false, 836, 836, 1f, 964f,
                false, false, false, false, false, false);
        full.setExpansionHeight(836f);
        System.out.println("full=" + full.computeExpansionFraction()
                + ":" + full.mExpanded + ":" + full.mFullyExpanded);

        State equal = new State(836f, false, false, 836, 836, 1f, 964f,
                false, false, false, false, false, false);
        equal.setExpansionHeight(836f);
        equal.setExpansionHeight(836f);
        System.out.println("equal_recomputed=" + equal.mExpanded + ":"
                + equal.mFullyExpanded + ":" + equal.updateCount + ":"
                + equal.listenerCount);

        State immediate = new State(836f, false, false, 836, 836, 0.35f,
                400f, true, false, false, false, false, false);
        immediate.setExpansionHeight(836f);
        System.out.println("immediate=" + immediate.computeExpansionFraction() + ":"
                + immediate.mExpanded + ":"
                + immediate.mFullyExpanded);

        State collapse = new State(836f, true, true, 836, 836, 0f, 0f,
                false, false, false, false, false, false);
        collapse.setExpansionHeight(836f);
        System.out.println("collapse=" + collapse.mExpanded + ":"
                + collapse.mFullyExpanded);

        State positive = new State(100f, false, false, 100, 300, 1f, 964f,
                false, false, false, false, false, false);
        positive.setExpansionHeight(200f);
        System.out.println("positive=" + positive.computeExpansionFraction()
                + ":" + positive.mExpanded + ":" + positive.mFullyExpanded);

        State positiveOutOfRange = new State(300f, true, true, 100, 300,
                1f, 964f, false, false, false, false, false, false);
        positiveOutOfRange.setExpansionHeight(400f);
        System.out.println("positive_out_of_range=" + positiveOutOfRange.mExpansionHeight
                + ":" + positiveOutOfRange.updateCount + ":"
                + positiveOutOfRange.listenerCount + ":"
                + positiveOutOfRange.mFullyExpanded);

        State nanFull = new State(836f, false, false, 836, 836, 1f, 964f,
                false, false, false, false, false, false);
        nanFull.setExpansionHeight(Float.NaN);
        State positiveInfinityFull = new State(836f, false, false, 836, 836, 1f,
                964f, false, false, false, false, false, false);
        positiveInfinityFull.setExpansionHeight(Float.POSITIVE_INFINITY);
        State negativeInfinityClosed = new State(836f, true, true, 836, 836, 0f,
                0f, false, false, false, false, false, false);
        negativeInfinityClosed.setExpansionHeight(Float.NEGATIVE_INFINITY);
        State positiveNonfinite = new State(200f, true, false, 100, 300, 1f,
                964f, false, false, false, false, false, false);
        positiveNonfinite.setExpansionHeight(Float.POSITIVE_INFINITY);
        State poisoned = new State(Float.NaN, true, true, 100, 300, 1f,
                964f, false, false, false, false, false, false);
        State resized = new State(836f, false, false, 836, 836, 1f, 964f,
                false, false, false, false, false, false);
        resized.setExpansionHeight(Float.NaN);
        resized.resize(700, 900);
        resized.setExpansionHeight(resized.mExpansionHeight);
        System.out.println("nonfinite=" + nanFull.mExpansionHeight + ":"
                + nanFull.computeExpansionFraction() + ":" + nanFull.mExpanded + ":"
                + nanFull.mFullyExpanded + ":" + positiveInfinityFull.mExpansionHeight
                + ":" + negativeInfinityClosed.mExpanded + ":"
                + positiveNonfinite.mExpansionHeight + ":"
                + positiveNonfinite.computeExpansionFraction() + ":"
                + poisoned.computeExpansionFraction());
        System.out.println("resized=" + resized.mExpansionHeight + ":"
                + resized.computeExpansionFraction() + ":" + resized.mExpanded + ":"
                + resized.mFullyExpanded + ":" + resized.updateCount);

        State overscroll = new State(100f, false, false, 100, 300, 1f,
                964f, false, false, false, false, true, false);
        overscroll.setExpansionHeight(200f);
        State doze = new State(100f, false, false, 100, 300, 1f, 964f,
                false, false, false, false, false, true);
        doze.setExpansionHeight(200f);
        State animatingAway = new State(100f, false, false, 100, 300, 1f,
                964f, false, false, false, true, false, false);
        animatingAway.setExpansionHeight(200f);
        System.out.println("guards=" + overscroll.mExpanded + ":"
                + doze.mExpanded + ":" + animatingAway.mExpanded);

        State hidden = new State(836f, false, false, 836, 836, 1f, 964f,
                false, true, false, false, false, false);
        hidden.setExpansionHeight(836f);
        System.out.println("hidden=" + hidden.computeExpansionFraction()
                + ":" + hidden.mExpanded + ":" + hidden.mFullyExpanded);

        State negative = new State(50f, false, false, 100, 50, 1f, 964f,
                false, false, false, false, false, false);
        State negativeClosed = new State(50f, false, false, 100, 50, 0f,
                0f, false, false, false, false, false, false);
        System.out.println("negative_range=" + negative.computeExpansionFraction()
                + ":" + negativeClosed.computeExpansionFraction());
    }}
}}
"""
        with tempfile.TemporaryDirectory(prefix="finite-qs-java-") as raw:
            directory = Path(raw)
            java_file = directory / "FiniteExpansionHarness.java"
            java_file.write_text(source, encoding="utf-8")
            subprocess.run(["javac", str(java_file)], check=True, capture_output=True, text=True)
            output = subprocess.check_output(
                ["java", "-cp", str(directory), "FiniteExpansionHarness"], text=True
            )
        values = dict(line.split("=", 1) for line in output.splitlines())
        self.assertEqual(values["closed"], "0.0:false:false")
        self.assertEqual(values["qqs"], "0.0:false:false")
        self.assertEqual(values["qqs_full_transition"], "true:true:1:1")
        self.assertEqual(values["qqs_collapse"], "false:false")
        self.assertEqual(values["zero_max"], "0.0:false:false")
        self.assertEqual(values["full"], "1.0:true:true")
        self.assertEqual(values["equal_recomputed"], "true:true:1:1")
        self.assertEqual(values["immediate"], "1.0:true:true")
        self.assertEqual(values["collapse"], "false:false")
        self.assertEqual(values["positive"], "0.5:true:false")
        self.assertEqual(values["positive_out_of_range"], "300.0:1:1:true")
        self.assertEqual(
            values["nonfinite"],
            "836.0:1.0:true:true:836.0:false:200.0:0.5:0.0",
        )
        self.assertEqual(values["resized"], "836.0:0.68:true:false:2")
        self.assertEqual(values["guards"], "false:false:false")
        self.assertEqual(values["hidden"], "0.0:false:false")
        self.assertEqual(values["negative_range"], "1.0:0.0")

    def test_helper_applies_exact_pristine_fixture_and_is_idempotent(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="finite-qs-expansion-") as raw:
            root = Path(raw)
            project, source, revision = make_fixture(helper, root)
            patch_copy = root / "finite.patch"
            shutil.copy2(PATCH, patch_copy)
            report = root / "receipt.json"
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            original_patch_relative = helper.PATCH_RELATIVE
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                helper.PATCH_RELATIVE = Path("finite.patch")
                first = helper.apply_patch(root, report, patch_copy)
                second = helper.apply_patch(root, report, patch_copy)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
                helper.PATCH_RELATIVE = original_patch_relative
            self.assertEqual(first["status"], "applied")
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(hashlib.sha256(source.read_bytes()).hexdigest(), helper.SOURCE_AFTER_SHA256)
            self.assertEqual(first["schema"], helper.REPORT_SCHEMA)
            self.assertEqual(first["source_inventory_roles"], helper.SOURCE_INVENTORY_ROLES)
            self.assertEqual(json.loads(report.read_text(encoding="utf-8"))["status"], "already_applied")
            self.assertEqual(git(project, "rev-parse", f"HEAD:{helper.SOURCE_FILE}"), helper.SOURCE_BLOB_SHA1)

    def test_helper_migrates_accepted_v25_after_state(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="finite-qs-migration-") as raw:
            root = Path(raw)
            project, source, revision = make_fixture(helper, root)
            source.write_bytes(LEGACY_AFTER_FIXTURE.read_bytes())
            report = root / "receipt.json"
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                first = helper.apply_patch(root, report, PATCH)
                second = helper.apply_patch(root, report, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(first["status"], "migrated_legacy_after")
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(
                hashlib.sha256(source.read_bytes()).hexdigest(), helper.SOURCE_AFTER_SHA256
            )
            self.assertEqual(
                git(project, "rev-parse", f"HEAD:{helper.SOURCE_FILE}"), helper.SOURCE_BLOB_SHA1
            )

    def test_actual_build_script_accepts_strict_migration_and_rejects_drift(self) -> None:
        helper = load_helper()
        script = (ROOT / "Scripts/build-android-guest.sh").read_text(encoding="utf-8")
        marker = 'SYSTEMUI_FINITE_QS_EXPANSION_PATCH_INFO="$(python3 - "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_REPORT" <<\'PY\'\n'
        validator = script.split(marker, 1)[1].split("\nPY\n", 1)[0]
        status_gate = next(
            line for line in script.splitlines()
            if line.startswith('[[ "$SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS" ==')
        )
        with tempfile.TemporaryDirectory(prefix="finite-qs-build-gate-") as raw:
            root = Path(raw)
            _, source, revision = make_fixture(helper, root)
            source.write_bytes(LEGACY_AFTER_FIXTURE.read_bytes())
            report = root / "receipt.json"
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                record = helper.apply_patch(root, report, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(record["status"], "migrated_legacy_after")
            # The temporary fixture has a synthetic Git commit; the production
            # validator must still check the real pinned AOSP revision.
            record["source_project_revision"] = original_revision

            def validate(value: dict[str, object]) -> subprocess.CompletedProcess:
                report.write_text(json.dumps(value), encoding="utf-8")
                return subprocess.run(
                    [sys.executable, "-", str(report)], input=validator,
                    text=True, capture_output=True,
                )

            for accepted_status in ("applied", "already_applied", "migrated_legacy_after", "migrated_v26_after"):
                with self.subTest(status=accepted_status):
                    candidate = dict(record, status=accepted_status)
                    result = validate(candidate)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(f"status={accepted_status}", result.stdout)
                    shell_result = subprocess.run(
                        ["bash", "-c", 'die() { return 1; }; '
                         + 'SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS="$1"; '
                         + status_gate, "finite-qs-status-gate", accepted_status],
                        text=True, capture_output=True,
                    )
                    self.assertEqual(shell_result.returncode, 0, shell_result.stderr)

            for field in (
                "legacy_source_after_sha256",
                "patch_sha256",
                "predecessor_source_after_sha256",
                "predecessor_patch_sha256",
                "strict",
            ):
                with self.subTest(tampered_migration_field=field):
                    candidate = dict(record, migration={**record["migration"], field: "tampered"})
                    result = validate(candidate)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("migration contract", result.stderr)
            self.assertNotEqual(validate(dict(record, status="unknown")).returncode, 0)
            rejected = subprocess.run(
                ["bash", "-c", 'die() { return 1; }; '
                 + 'SYSTEMUI_FINITE_QS_EXPANSION_PATCH_STATUS=unknown; ' + status_gate],
                text=True, capture_output=True,
            )
            self.assertNotEqual(rejected.returncode, 0)

    def test_helper_migrates_accepted_v26_after_state(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="finite-qs-v26-migration-") as raw:
            root = Path(raw)
            project, source, revision = make_fixture(helper, root)
            source.write_bytes(V26_AFTER_FIXTURE.read_bytes())
            report = root / "receipt.json"
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                first = helper.apply_patch(root, report, PATCH)
                second = helper.apply_patch(root, report, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(first["status"], "migrated_v26_after")
            self.assertEqual(second["status"], "already_applied")
            self.assertEqual(
                hashlib.sha256(source.read_bytes()).hexdigest(), helper.SOURCE_AFTER_SHA256
            )
            self.assertEqual(
                git(project, "rev-parse", f"HEAD:{helper.SOURCE_FILE}"), helper.SOURCE_BLOB_SHA1
            )

    def test_v26_predecessor_archives_are_immutable(self) -> None:
        helper = load_helper()
        self.assertEqual(hashlib.sha256(V26_PATCH.read_bytes()).hexdigest(), helper.V26_LEGACY_PATCH_SHA256)
        self.assertEqual(hashlib.sha256(V26_PROVENANCE.read_bytes()).hexdigest(), helper.V26_LEGACY_PROVENANCE_SHA256)
        self.assertEqual(hashlib.sha256((ROOT / "GuestOS/systemui/apply-finite-qs-expansion-v26-legacy.py").read_bytes()).hexdigest(), helper.V26_LEGACY_HELPER_SHA256)
        self.assertEqual(hashlib.sha256(V26_AFTER_FIXTURE.read_bytes()).hexdigest(), helper.V26_LEGACY_SOURCE_AFTER_SHA256)

    def test_legacy_v25_patch_and_provenance_are_immutable(self) -> None:
        helper = load_helper()
        self.assertEqual(
            hashlib.sha256(LEGACY_PATCH.read_bytes()).hexdigest(), helper.LEGACY_PATCH_SHA256
        )
        self.assertEqual(
            hashlib.sha256(LEGACY_PROVENANCE.read_bytes()).hexdigest(),
            helper.LEGACY_PROVENANCE_SHA256,
        )
        self.assertEqual(
            hashlib.sha256(LEGACY_AFTER_FIXTURE.read_bytes()).hexdigest(),
            helper.LEGACY_SOURCE_AFTER_SHA256,
        )
        record = json.loads(LEGACY_PROVENANCE.read_text(encoding="utf-8"))
        self.assertEqual(record["receipt_contract"]["schema"], helper.LEGACY_REPORT_SCHEMA)
        self.assertEqual(record["source_file"]["after_sha256"], helper.LEGACY_SOURCE_AFTER_SHA256)
        self.assertEqual(record["contract"], helper.LEGACY_EXPANSION_CONTRACT)

    def test_helper_rejects_modified_source_before_writes(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="finite-qs-reject-") as raw:
            root = Path(raw)
            _, source, revision = make_fixture(helper, root)
            source.write_bytes(source.read_bytes() + b"\n// unrelated edit\n")
            report = root / "receipt.json"
            original = source.read_bytes()
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                with self.assertRaisesRegex(helper.PatchError, "unknown working-tree state"):
                    helper.apply_patch(root, report, PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision
            self.assertEqual(source.read_bytes(), original)
            self.assertFalse(report.exists())

    def test_helper_rejects_unpinned_source_commit_before_writes(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="finite-qs-reject-revision-") as raw:
            root = Path(raw)
            _, source, _ = make_fixture(helper, root)
            report = root / "receipt.json"
            original = source.read_bytes()
            with self.assertRaisesRegex(helper.PatchError, "revision drifted"):
                helper.apply_patch(root, report, PATCH)
            self.assertEqual(source.read_bytes(), original)
            self.assertFalse(report.exists())

    def test_helper_rejects_symlinked_source_and_tampered_patch(self) -> None:
        helper = load_helper()
        with tempfile.TemporaryDirectory(prefix="finite-qs-reject-") as raw:
            root = Path(raw)
            _, source, revision = make_fixture(helper, root)
            target = root / "controller-target.java"
            shutil.copy2(source, target)
            source.unlink()
            source.symlink_to(target)
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                with self.assertRaisesRegex(helper.PatchError, "missing or symlinked"):
                    helper.apply_patch(root, root / "receipt.json", PATCH)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision

        with tempfile.TemporaryDirectory(prefix="finite-qs-reject-patch-") as raw:
            root = Path(raw)
            _, _, revision = make_fixture(helper, root)
            tampered = root / "tampered.patch"
            tampered.write_bytes(PATCH.read_bytes().replace(b"1.0f : 0.0f", b"1.1f : 0.0f", 1))
            original_revision = helper.SYSTEMUI_PROJECT_REVISION
            try:
                helper.SYSTEMUI_PROJECT_REVISION = revision
                with self.assertRaisesRegex(helper.PatchError, "patch hash changed"):
                    helper.apply_patch(root, root / "receipt.json", tampered)
            finally:
                helper.SYSTEMUI_PROJECT_REVISION = original_revision


if __name__ == "__main__":
    unittest.main()
