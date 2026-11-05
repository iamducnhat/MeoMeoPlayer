# Guest visual validation

The visual matrix checks one disposable Android session. It records the APKs
actually installed in that session before changing display or theme settings.
An offline plan, a successful build, and a rendered guest screenshot establish
different things; the report keeps those results separate.

## Choose a binding

The historical b629 profile requires its immutable image-membership receipt.
That receipt is held in the private QA archive and is not included in the source
checkout. Supply it explicitly with `--membership` when reproducing that
historical plan, and keep it unchanged when testing a newer build.

For a current guest, use the `runtime_app_binding` profile. Its receipt binds:

- the session's device UUID and epoch;
- the managed distribution's release, manifest, engine, ADB and package root;
- the ordered image-inventory fingerprint, computed with the native runtime's
  algorithm;
- a separate raw system-image artifact identity;
- the canonical Home and Root manifests;
- the installed base-APK hashes and verified resource/signing proof.

The distribution-inventory fingerprint is not the raw `system.img` file hash.
Installed APKs can also differ from the copies in the immutable image after a
normal host refresh. A runtime binding describes that installed state; it does
not become image-membership evidence.

Create the receipt from read-only observations of the explicit private ADB
session and its signed app-resource proof. The producer contract is defined in
`Scripts/plan-guest-visual-matrix.py`. Home and Root must each have one base APK;
this audit rejects split layouts. The signer identity comes from the verified
resource proof bound to those exact APK bytes, rather than an independent
runtime certificate inspection.

## Plan and run

Use paths for the disposable session and its evidence directory:

```sh
MEOMEO_QA_RECEIPT=/path/to/runtime-app-binding.json
MEOMEO_QA_PLAN=/path/to/plan.json
MEOMEO_QA_SESSION=/path/to/runtime/session.json
MEOMEO_QA_OUTPUT=/path/to/visual-results

python3 Scripts/plan-guest-visual-matrix.py \
  --root "$PWD" \
  --runtime-binding "$MEOMEO_QA_RECEIPT" \
  --output "$MEOMEO_QA_PLAN"

python3 Scripts/audit-guest-visual-matrix.py \
  --root "$PWD" \
  --plan "$MEOMEO_QA_PLAN" \
  --runtime-binding "$MEOMEO_QA_RECEIPT" \
  --session "$MEOMEO_QA_SESSION" \
  --output "$MEOMEO_QA_OUTPUT" \
  --live --allow-mutations
```

The live audit reopens the original receipt, source manifests and resource
proof, rebuilds the canonical release, and compares it with the saved plan.
It then checks the live session and installed APKs before the first case.
A mismatch at this stage stops without writing guest settings. A fence failure
before a case's configuration step also avoids restoration writes.

Once a case starts changing settings, its cleanup restores the captured state.
The runner records restoration failures. Do not treat a partial report as a
successful restore or a completed visual review.

Restore treats a finite positive `font_scale` as a numeric setting: Android may
canonicalize captured text such as `1.00` to `1.0`, so the report keeps both the
raw-text comparison and the effective numeric comparison. The captured
`system_locales` backing value is reapplied after Home has settled; a captured
`null` deletes the setting rather than writing a guessed locale. A failed or
non-finite value remains a restore failure.

## Review the result

Inspect the captured images and hierarchies for clipping, overlap, readable
labels, reachable final rows and controls, fixed-footer behavior, empty states,
and keyboard focus. A bounded screenshot or geometry check does not establish
complete accessibility acceptance.

Portrait captures require `--include-guest-only-portrait`. They remain guest
observations while the host transport lacks the required orientation metadata.
Cases outside the declared logical-size envelope remain blocked, rather than
being silently clamped or counted as passed.

Guest captures do not prove native Metal presentation. Native host controls,
window resizing, and presentation counters require their own actual-window
checks under `macOS-27-UI-Guidelines.md`.

## Recorded 24 October follow-up

The fresh `4f8` fixture with a signed Root 0.5.10 update produced actual PNG/XML
pairs for the six original required landscape cases: light and dark at 240 DPI,
120 DPI, 640 DPI, 640 DPI with font scale 2.0, and 2560 × 1440 at 640 DPI.
Every case restored its captured display/theme settings exactly. These runs
used the explicit runtime binding and installed Home/Root APK hashes.

## Expanded accessibility follow-up matrix

The plan schema is now `meomeoplayer.guest-visual-matrix-plan.v3`. It keeps the
original six required landscape cases and adds three required landscape cases:

- `landscape-low-density-120-font2-light` — `1600×900 @ 120 dpi`, font scale
  `2.0`, light theme;
- `landscape-mid-480-font13-dark` — `1600×900 @ 480 dpi`, font scale `1.3`,
  dark theme;
- `compact-dark-640-font2` — `1600×900 @ 640 dpi`, font scale `2.0`, dark
  theme.

These cases use the same five-surface capture contract as the original matrix:
Home, empty drawer, filtered drawer, Root, and Quick Settings. They do not
claim a visible-IME pass or all-tile Quick Settings reachability. The existing
bounded probes may record those observations when a real safe node is exposed;
otherwise the probe remains blocked. RTL activation remains a separate blocked
case because the complete privileged setting/property/locale sequence is not
available to the runner, and dynamic color remains captured guest state.

The matrix also includes four explicit portrait guest-only cases for the narrow
accessibility envelope: `900×1600 @ 640 dpi` derives `225×400dp`, with font
scales `1.0` and `2.0` in both light and dark themes. Their IDs are
`portrait-900x1600-640-font1-light`, `portrait-900x1600-640-font1-dark`,
`portrait-900x1600-640-font2-light`, and
`portrait-900x1600-640-font2-dark`. They are deliberately classified as
`blocked_orientation_transport`; selecting them with
`--include-guest-only-portrait` can produce partial ADB guest evidence, but none
can pass host presentation until the orientation field is carried through the
native display/input transport.

To run only the three new cases after the explicit runtime binding and session
have been refreshed, pass each canonical ID to the live worker:

```sh
python3 Scripts/audit-guest-visual-matrix.py \
  --root "$PWD" \
  --plan "$MEOMEO_QA_PLAN" \
  --runtime-binding "$MEOMEO_QA_RECEIPT" \
  --session "$MEOMEO_QA_SESSION" \
  --output "$MEOMEO_QA_OUTPUT" \
  --case-id landscape-low-density-120-font2-light \
  --case-id landscape-mid-480-font13-dark \
  --case-id compact-dark-640-font2 \
  --live --allow-mutations
```

Unselected required cases are recorded as `not_selected`; they do not turn the
selected-case gate into an incomplete result. The report remains pending manual
visual review until the captured PNG/XML pairs are reviewed.

Manual review viewed all thirty primary images. Home kept five columns and
its dock within the screen. At font scale 2.0, the existing launcher policy
ellipsized some visual labels while preserving their full accessibility
labels. Root and compact Quick Settings showed partial scroll content in the
first frame; this must be assessed with reachability evidence rather than
screen-edge bounds alone. Root's native SearchView parent is larger than its
36dp text child, so the child's XML bounds alone do not prove its effective
touch area. Likewise, Home's full-screen drawer backdrop intentionally
covers an underlying grid; sibling rectangle overlap is not by itself an
input-routing failure.

One dark empty-drawer PNG showed Home despite the matching XML describing an
open drawer. That original capture remains excluded from visual acceptance.
Three separate recaptures then showed the correct dark empty drawer; they
do not establish that the intermittent capture mismatch has been eliminated.
The carrier label is selected in the XML and changes its visible substring
across static captures. Marquee versus unintended truncation remains
unresolved without a time sequence or the exact compiled layout behavior.

The runner now checks surface-specific anchors, waits for stable semantic
samples, and can retry a lost Quick Settings expansion once. Root manager
anchors exclude consent dialogs from manager captures. A screenshot is
bracketed by semantic XML checks and a session fence, and PNG chunks/CRC/zlib
are validated. These checks do not synchronize pixels and XML to one frame;
manual image review is still required. No-op Home scrolls are not accepted as
reachability evidence when content actually overflows.

Before a drawer capture, the runner parses the guest input-method visibility
fields, using AOSP's perceptible `IME_VISIBLE` bit rather than treating the
connected `IME_ACTIVE` bit as visible. The server window bit and the selected
IME service's `mIsInputViewShown` flag describe different layers, while
`mInputShown` records the server's last show request. The runner sends Back
only when the window bit and client view agree that the input view is visible;
on disagreement it records the bounded field values and skips navigation.
Missing, contradictory, or unsupported fields fail closed. After an actual
Back, the runner polls the diagnostic fields to verify the hidden state, and
the final drawer query is then reacquired and checked again. This prevents an
already-hidden or unconfirmed IME from turning Back into drawer navigation,
but it does not make the XML and screenshot channels atomic.


## Home 0.9.20 first-touch regression, 25 October 2026

The Home 0.9.19 Search control could take touch-mode focus on its first tap
without opening the drawer. Home 0.9.20 requests focus on `ACTION_DOWN` and
returns the event to the native View handler. Click activation still belongs
to the native `ACTION_UP` path; the change does not invoke a second tap or
manually open the drawer on pointer-down.

The platform-signed APK has SHA-256
`fb210f2f0a7e92f6503668784b042435685ae03547f81b15944305c3d7e9ea4d`.
It was installed only into the disposable Host046 guest on the complete
Home0919 system image. This updated-APK fixture is separate from the new
Home0920 full-image build.

All three selected configurations opened the real drawer after one touchscreen
tap: 120 DPI/font scale 2/light, 480 DPI/font scale 1.3/dark, and
640 DPI/font scale 2/dark. Each capture contained the visible, focused drawer
EditText on attempt one, with `retry_used=false`. Search produced the expected
empty result for `NoSuchMeoMeoApp999` and a Settings match for `Settings`.
The session and boot identities stayed unchanged, and the runner restored
320 DPI, font scale 1, light appearance and rotation zero.

The gate receipt is
`QA/host036-normal-v2-20261024/Metrics-home0920-host046/home0920-one-tap-live-20261025/home0920-first-tap-gate-receipt.json`,
SHA-256
`69aeb0a31f793ce076af6e1ec849df954feb6090bab7b4465d5e3b937d3766db`.
The selected-case visual matrix remains incomplete while Root and Quick
Settings reachability are checked. These observations do not establish
TalkBack acceptance, the full density/orientation matrix, or fresh-boot
acceptance of the complete Home0920 image.

## Native permission action reachability

At high density and large font scale, Android's native PermissionController
may expose the attributed grant dialog and owned permission message while its
action row is below the first UiAutomator viewport. The harness records that
dialog capture as a real surface only after the focused PermissionController
`GrantPermissionsActivity`, the installed probe UID/package, and the current
guest boot fence agree. It does not tap from the older request hierarchy.

When an action is not visible, the runner derives an upward gesture only from
the fresh, fully contained native `ScrollView` that owns the grant content. It
reacquires the focused window, current caller record, hierarchy, and scroll
geometry after each gesture, requires a geometry change, and stops after three
bounded gestures. Each attempt stores separate before/after XML,
WindowManager, ActivityManager, and PNG observations under
`permission-reachability/<attempt-id>/`, along with the action's full bounds.
Those files remain separate observations and do not establish an atomic
pixel/XML frame.

After an Allow or Deny input dispatch, the runner waits for both the expected
runtime permission state and the owned probe `MainActivity` to be resumed. A
successful ADB tap alone is not recorded as a permission decision. If the
dialog itself was captured successfully but a later action cannot be reached,
the report keeps the permission surface as a successful capture and records a
separate `*-dismiss` incomplete row; cleanup still requires exact owned-dialog
attribution and a verified dismissal.
