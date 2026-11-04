# Guest Safety Center registration

The guest build keeps the Android 16 Safety Center configuration from the
pinned `android-16.0.0_r4` AOSP tag and applies a small, content-guarded source
registration with `Scripts/patch-guest-safety-center.py`.

The helper adds a stateful, titled and summarized group containing the hidden
dynamic `AdvancedProtection` source for the operator-provided
`com.google.android.gms` package. It also adds a `type="hidden"` group for the
`AdvancedProtectionIssueSource` issue-only source. Existing AOSP sources and
their semantics are preserved. The helper does not modify GMS APKs, enable a
feature, manufacture a status, or make a Play Integrity or certification
claim. A GMS build must publish real Safety Center data through the Android
Safety Center API for an entry or issue to appear.

The two patched upstream inputs are recorded in the build receipt:

- [Safety Center raw-v36 configuration](https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-16.0.0_r4/SafetyCenter/Resources/res/raw-v36/safety_center_config.xml), SHA-256 `289b35d0986cb9795173dd71d467f8959d42d5c71c67f92633c5baed7952294a` before the patch.
- [Safety Center API-36 strings](https://android.googlesource.com/platform/packages/modules/Permission/+/refs/tags/android-16.0.0_r4/SafetyCenter/Resources/res/values-v36/strings.xml), SHA-256 `4699e03b38e52efd332401105cd11fdcfbcbe25fa511e9f60c0dbfbe7c813342` before the patch.

The helper is idempotent for its exact patched bytes and rejects a modified or
partially patched upstream pair. The normal remote build launcher uploads the
helper as an explicit source file and verifies it in the strict source
inventory.
