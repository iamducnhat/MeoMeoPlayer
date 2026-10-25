#!/usr/bin/env python3
"""Offline contract checks for the MeoMeo root initial package state."""

from __future__ import annotations

from pathlib import Path
import unittest
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[2]
PRODUCT_ROOT = ROOT / "GuestOS/device/meomeo/meomeo_arm64"
STATE_XML = PRODUCT_ROOT / "sysconfig/initial-package-stopped-states-meomeo.xml"
PRODUCT_MK = PRODUCT_ROOT / "meomeo_arm64.mk"
ROOT_PACKAGE = "dev.meomeoplayer.root"
STATE_FILENAME = STATE_XML.name


class RootInitialPackageStateTests(unittest.TestCase):
    def test_allowlist_is_exact_and_keeps_root_initially_unstopped(self) -> None:
        root = ET.parse(STATE_XML).getroot()
        self.assertEqual(root.tag, "config")
        entries = list(root)
        self.assertEqual(len(entries), 1)
        self.assertEqual(entries[0].tag, "initial-package-state")
        self.assertEqual(entries[0].attrib, {
            "package": ROOT_PACKAGE,
            "stopped": "false",
        })

    def test_product_installs_allowlist_into_product_sysconfig(self) -> None:
        makefile = PRODUCT_MK.read_text(encoding="utf-8")
        expected = (
            "$(MEOMEO_DEVICE_PATH)/sysconfig/"
            f"{STATE_FILENAME}:$(TARGET_COPY_OUT_PRODUCT)/etc/sysconfig/"
            f"{STATE_FILENAME}"
        )
        self.assertIn(expected, makefile)
        self.assertNotIn("config_stopSystemPackagesByDefault", makefile)
        self.assertNotIn("am force-stop dev.meomeoplayer.root", makefile)
        self.assertNotIn("pm unstop dev.meomeoplayer.root", makefile)

    def test_root_consent_defaults_remain_separate_from_package_state(self) -> None:
        makefile = PRODUCT_MK.read_text(encoding="utf-8")
        self.assertIn("persist.meomeo.root.enabled=0", makefile)
        self.assertIn("PRODUCT_SYSTEM_EXT_PROPERTIES", makefile)


if __name__ == "__main__":
    unittest.main()
