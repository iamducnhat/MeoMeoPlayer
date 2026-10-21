# MeoMeoHome icon and layout sources

MeoMeoHome does not download an icon pack at runtime. Play Store, Settings,
Files, MeoMeo Root, and every third-party/user app icon come from the installed
package's `ApplicationInfo` through `PackageManager`. Adaptive package icons
are passed through to Android's own mask and safe zone. Legacy package icons
receive one neutral dynamic-color container owned by the launcher.

The Arcticons files below remain in the source tree because the managed guest
packaging contract keeps the original resource payload available to older
images and offline resource audits. The current launcher does not render
those colored utility plates or substitute them for an installed package icon.

## Retained legacy artwork

The utility artwork is sourced from the official
[Arcticons repository](https://github.com/Arcticons-Team/Arcticons), pinned to
commit
[`90a4343510f35e33421f0a41df5debc29c3604d1`](https://github.com/Arcticons-Team/Arcticons/tree/90a4343510f35e33421f0a41df5debc29c3604d1).
The upstream project describes itself as a monotone line-based Android icon
pack. Its README says the repository code uses GPL-3.0 and the icon artwork
uses [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/); the upstream `LICENSE` is retained beside the source SVGs
under `assets/arcticons/`.

| Home item | Upstream SVG | Source SHA-256 | Android raster | Raster SHA-256 |
| --- | --- | --- | --- | --- |
| Settings | [`icons/white/settings.svg`](https://raw.githubusercontent.com/Arcticons-Team/Arcticons/90a4343510f35e33421f0a41df5debc29c3604d1/icons/white/settings.svg) | `69c05dde6933b106fceb13ea4b95ba9657aeaacfa32fca72737efece40ebce5d` | `@drawable/meomeo_settings` | `09094adce8dfb550ad8603d222ef34cce7e90a4e6cc1934622dc5efe752d4f22` |
| Files | [`icons/white/folder.svg`](https://raw.githubusercontent.com/Arcticons-Team/Arcticons/90a4343510f35e33421f0a41df5debc29c3604d1/icons/white/folder.svg) | `73f5527edb369b64e0814727fb2f8dd9682717e43ba1ea704e093afbeceae38a` | `@drawable/meomeo_folder` | `f544433e799fdea96d42afd907e00d896e9d5af1c4ed8c82c2b9a10ff09380a4` |
| MeoMeo Root | [`icons/white/shield.svg`](https://raw.githubusercontent.com/Arcticons-Team/Arcticons/90a4343510f35e33421f0a41df5debc29c3604d1/icons/white/shield.svg) | `8a74ea4d7b3bf25de0bd79c1e89292ae65381c3b3241ecc96a29fb103484f470` | `@drawable/meomeo_root` | `072d1f99efbb821f07038d8d2251584521e0b8ddf196fec13b31db2c3730976b` |

The source SVGs are retained unchanged. They were rasterized once at 256x256
with `rsvg-convert -w 256 -h 256`; no path was redrawn and no stroke weight
was changed. They are not selected by the modern launcher path. PackageManager
rendering is now the source of truth for all visible app entries.

## Rendering guidance used

- [Android adaptive icon design](https://developer.android.com/develop/ui/compose/system/icon_design_adaptive)
- [AOSP adaptive icon implementation](https://source.android.com/docs/core/display/adaptive-icons)
- [Views edge-to-edge guidance](https://developer.android.com/develop/ui/views/layout/edge-to-edge)

For an `AdaptiveIconDrawable`, `MainActivity` returns the drawable directly
to `ImageView`, leaving the platform mask and documented safe zone intact.
Legacy drawables use one neutral dynamic-color container with a small inset.
This avoids a second nested mask for Play Store and game icons and keeps
product shortcuts consistent with the installed Android package artwork.
