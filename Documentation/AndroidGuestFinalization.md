# Incremental Android guest finalization

`Scripts/finalize-android-guest-export.py` repairs an incremental AOSP run that
invoked `m` directly and therefore did not execute the provenance phase after
`emu_img_zip`. It is a Linux-only orchestration command for an existing,
pinned AOSP checkout.

The command copies a frozen source staging tree into a new run directory,
checks the two-file source delta against its recorded before and after
SHA-256 values, and invokes the existing `Scripts/build-android-guest.sh` with
`--no-sync`. The existing builder remains the owner of AOSP source guards,
resource validation, patch receipts, emulator-input hashes, artifact hashes,
and the textual build provenance. The finalizer then verifies those generated
files against the current product output and copies the explicit 33-file guest
selection into a new export directory.

The source template, AOSP checkout, and published exports are never replaced.
The output run directory is create-only. A source archive containing a
symlink, an unexpected path, a baseline mismatch, a stale old-run marker, or a
metadata hash mismatch fails before an export is reported. The resulting
receipt is `finalization-receipt.json`; its status is
`BUILT_NOT_BOOT_VERIFIED_EXPORT_READY`, so boot, Play Store, root, and UI
acceptance remain separate runtime gates.

Run the focused offline tests from the recovery checkout with:

```sh
python3 -m unittest discover -s Tests/AzureGuestBuilder -p 'test_finalize_android_guest_export.py' -v
```
