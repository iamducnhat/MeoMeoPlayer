# MeoMeoHome icon and layout sources

MeoMeoHome does not download an icon pack at runtime. Play Store and every
third-party/user app icon come from the installed package's `ApplicationInfo`
through `PackageManager`. Adaptive package icons are passed through to
Android's own mask and safe zone. Legacy package icons receive one neutral
dynamic-color container owned by the launcher.

Launcher-owned utility glyphs are the deliberate exception: the Home package
identity, Settings, Files, and MeoMeo Root use the official Phosphor Bold
vectors listed below, while
Search and Close/Clear use the same family for visual continuity. They remain
Android-native vector drawables and are tinted at runtime from the resolved
dynamic palette. Product shortcuts use small stable identity containers
(Settings blue, Files amber, MeoMeo Root violet) with white glyphs; launcher
actions remain dynamic monochrome controls. The launcher never replaces Play
Store or a third-party app's package icon with one of these glyphs.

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

## Current Phosphor system utility vectors

The current launcher-owned vectors are converted from the official Phosphor
Core SVG assets. The source repository is pinned to commit
[`2b75f3ad12b420c9504ef05df8d2564a28f8500e`](https://github.com/phosphor-icons/core/tree/2b75f3ad12b420c9504ef05df8d2564a28f8500e)
and is distributed under the MIT license. The pinned license is retained at
`assets/phosphor/LICENSE`. Each Android vector keeps the upstream 256x256
viewBox and path geometry; only the fill is expressed as a tintable Android
vector color so light/dark dynamic palettes can choose the appropriate
foreground at runtime.

| Home role | Phosphor Bold asset | Android vector | Source SHA-256 |
| --- | --- | --- | --- |
| Home launcher icon | [`house-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/house-bold.svg) | `@mipmap/ic_launcher` (`@drawable/ic_home_foreground`) | `25f4b1504212c7c064054bd1d02ddaaf0a4e16ed49c6b08b23c3dc1f74e1d446` |
| Settings | [`gear-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/gear-bold.svg) | `@drawable/phosphor_gear_bold` | `b70f71ce6d08d59ee13575d7278737ff6dc2011adb5d126c9090641bc783fdd2` |
| Files | [`folder-simple-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/folder-simple-bold.svg) | `@drawable/phosphor_folder_simple_bold` | `afaabcb4adf34642f0208c8d6c38aa9e214c7dbc31988d2ee1eab48298f04396` |
| MeoMeo Root | [`shield-check-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/shield-check-bold.svg) | `@drawable/phosphor_shield_check_bold` | `da3d313e3cec48b0cf45865d791f4838b5841df2ef564467d02b15ff20f507f3` |
| Search | [`magnifying-glass-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/magnifying-glass-bold.svg) | `@drawable/phosphor_magnifying_glass_bold` | `b73e393b20bff0aaee96b9e325d0276fe1ab5fc81b5080633a95827bd14ebae6` |
| Close/Clear | [`x-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/x-bold.svg) | `@drawable/phosphor_x_bold` | `d540487912a267d83c495954b24ca07981002fda05ee2ea0b492d8fc188d1c3e` |

The path conversion is source-controlled and auditable from the upstream raw
URLs and hashes above; the APK does not fetch SVGs or depend on a network at
runtime. The Home renderer applies Android's framework adaptive mask to the
utility container where available, so the icon corner geometry remains owned
by the device overlay and matches installed adaptive icons.

## Rendering guidance used

- [Android adaptive icon design](https://developer.android.com/develop/ui/compose/system/icon_design_adaptive)
- [AOSP adaptive icon implementation](https://source.android.com/docs/core/display/adaptive-icons)
- [Views edge-to-edge guidance](https://developer.android.com/develop/ui/views/layout/edge-to-edge)

For an `AdaptiveIconDrawable`, `MainActivity` returns the drawable directly
to `ImageView`, leaving the platform mask and documented safe zone intact.
Legacy drawables use one neutral dynamic-color container with a small inset.
This avoids a second nested mask for Play Store and game icons and keeps
product shortcuts consistent with the installed Android package artwork.
