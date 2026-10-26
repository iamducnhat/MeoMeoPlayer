# MeoMeo Root app icon

The adaptive app icon uses the official Phosphor Icons Regular
`shield-check` vector, one weight lighter than the launcher utility glyphs.
The foreground keeps the original 256x256 path geometry and scales it into the
adaptive foreground safe zone; Android still applies the product's framework
`config_icon_mask`. The background is the stable MeoMeo Root violet
`#6949AA`, while the foreground remains white in light and dark mode.

- Upstream repository: <https://github.com/phosphor-icons/core>
- Upstream commit: `2b75f3ad12b420c9504ef05df8d2564a28f8500e`
- Source: <https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/regular/shield-check.svg>
- Source SHA-256: `bb04d552c0baaaabd90f7eb60760cb0c7ddb7e9f47e4b76e9599ddd7dfd8eaa7`
- License: `assets-source/LICENSE-Phosphor.txt` (MIT)
- Local original: `assets-source/shield-check-regular.svg` (POSIX newline retained; local SHA-256 `e0ed8d2d4c6f7c0baed041114f3ab967a400f467790b9b9ecfcfc8728fd99480`)
- Android foreground: `res/drawable/ic_root_foreground.xml`
- Conversion: preserve the 256x256 path, set the Android vector viewport to
  108x108, and use a 0.20 scale with 28.4/108 translation. The source
  artwork's bounds are thereby centered around (54,54) at approximately
  40x41 viewport units inside the adaptive foreground safe zone; a 1080px
  librsvg render measures the non-transparent bounds at approximately
  `x=34..74`, `y=35.6..77.2` (40x41.6 viewport units). The framework then
  masks the completed adaptive icon.

The previous Material Icons source remains in the repository only as a
license/audit record for the older product revision; it is no longer selected
by the RootManager manifest.

No Pixel proprietary app artwork is included.

## RootManager SearchView utility vectors

RootManager keeps Android's native `SearchView` for query entry, focus,
clear, IME, and accessibility behavior. Its two framework child images are
replaced at runtime with exact copies of the launcher-owned Phosphor Bold
vectors above so the Root and Home surfaces use the same optical glyphs.
The copies are intentionally byte-identical to the Home resources; RootManager
does not redraw or fetch them at runtime.

| RootManager role | Phosphor Bold asset | Android vector | Copied local SHA-256 |
| --- | --- | --- | --- |
| Search | [`magnifying-glass-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/magnifying-glass-bold.svg) | `@drawable/phosphor_magnifying_glass_bold` | `e3a0e04a382593151944bf238229f4818b0df929f3bdd2604982e8f497cff0d3` |
| Clear | [`x-bold.svg`](https://raw.githubusercontent.com/phosphor-icons/core/2b75f3ad12b420c9504ef05df8d2564a28f8500e/assets/bold/x-bold.svg) | `@drawable/phosphor_x_bold` | `9ed3a23b3d73b421769413b4c68a09985df1f8e68036591683c9577cdec79e79` |

The root-consent foreground notification keeps the pinned Phosphor Bold
`shield-check` source. The app icon uses Regular so the small launcher glyph
does not carry the heavier notification weight. The notification copy resolves
the authenticated caller UID to installed application labels before it is
posted; it falls back to the UID when package metadata is unavailable.

The upstream SVG source hashes are recorded in the MeoMeoHome table above;
the pinned MIT notice is `assets-source/LICENSE-Phosphor.txt`.
