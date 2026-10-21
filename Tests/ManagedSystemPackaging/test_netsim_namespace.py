"""Focused tests for the per-launch netsim namespace contract.

These tests do not start QEMU or netsimd.  They prove the launch boundary
that matters here: two runs receive different private TMPDIR values below
their own runtime roots, the values have the trailing slash expected by the
emulator, and a replaced namespace cannot be used silently.
"""

from __future__ import annotations

import importlib.util
from pathlib import Path
import stat
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
SOAK_SCRIPT = ROOT / "Scripts" / "soak-angle-metal.py"
CLONE_SCRIPT = ROOT / "Scripts" / "validate-managed-guest-upgrade-clone.py"


def load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class NetsimNamespaceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.soak = load_module("meomeo_netsim_soak", SOAK_SCRIPT)
        cls.clone = load_module("meomeo_netsim_clone", CLONE_SCRIPT)

    def test_two_runtime_namespaces_are_distinct_private_trailing_slash_values(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-netsim-") as temporary:
            root = Path(temporary)
            runtime_one = root / "instance-one" / "runtime"
            runtime_two = root / "instance-two" / "runtime"
            runtime_one.mkdir(parents=True)
            runtime_two.mkdir(parents=True)

            first = self.soak.create_private_netsim_tmpdir(runtime_one, namespace="netsim-one")
            second = self.soak.create_private_netsim_tmpdir(runtime_two, namespace="netsim-two")
            first_value = self.soak.verified_private_netsim_tmpdir(first, runtime_one)
            second_value = self.soak.verified_private_netsim_tmpdir(second, runtime_two)

            self.assertNotEqual(first, second)
            self.assertNotEqual(first_value, second_value)
            self.assertTrue(first_value.endswith("/"))
            self.assertTrue(second_value.endswith("/"))
            self.assertEqual(first.parent.name, "privatevalidationwork")
            self.assertEqual(second.parent.name, "privatevalidationwork")
            self.assertEqual(stat.S_IMODE(first.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE(second.stat().st_mode), 0o700)
            self.assertIn("privatevalidationwork", first_value)
            self.assertIn("privatevalidationwork", second_value)

    def test_clone_helper_uses_same_owned_namespace_contract(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-netsim-clone-") as temporary:
            runtime = Path(temporary) / "instance-clone" / "runtime"
            runtime.mkdir(parents=True)
            namespace = self.clone.create_private_netsim_tmpdir(runtime, namespace="netsim-clone")
            value = self.clone.verified_private_netsim_tmpdir(namespace, runtime)
            self.assertEqual(namespace.parent.name, "privatevalidationwork")
            self.assertTrue(value.endswith("/"))
            self.assertEqual(stat.S_IMODE(namespace.stat().st_mode), 0o700)

    def test_soak_launch_environment_binds_tmpdir_and_android_tmp_together(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-netsim-env-") as temporary:
            root = Path(temporary)
            backend = root / "backend.dylib"
            backend.write_bytes(b"fixture")
            runner = self.soak.HardwareSoak(duration=1, root=root / "runs", backend=backend)
            runner.sdk = root / "sdk"
            runner.sdk.mkdir()
            runner.avd_home = root / "avd-home"
            runner.avd_home.mkdir()
            env = runner.environment()
            self.assertEqual(env["TMPDIR"], env["ANDROID_TMP"])
            self.assertEqual(env["NETSIM_INSTANCE"], "1")
            self.assertEqual(env["NETSIM_ARGS"], "")
            self.assertTrue(env["TMPDIR"].endswith("/"))
            self.assertIn("privatevalidationwork", env["TMPDIR"])

    def test_symlink_replacement_is_rejected_before_launch(self) -> None:
        with tempfile.TemporaryDirectory(prefix="meomeo-netsim-symlink-") as temporary:
            root = Path(temporary)
            runtime = root / "runtime"
            runtime.mkdir()
            namespace = self.soak.create_private_netsim_tmpdir(runtime, namespace="netsim-race")
            replacement = root / "outside"
            replacement.mkdir()
            namespace.rmdir()
            namespace.symlink_to(replacement, target_is_directory=True)
            with self.assertRaisesRegex(RuntimeError, "outside|real directory|private netsim"):
                self.soak.verified_private_netsim_tmpdir(namespace, runtime)


if __name__ == "__main__":
    unittest.main()
