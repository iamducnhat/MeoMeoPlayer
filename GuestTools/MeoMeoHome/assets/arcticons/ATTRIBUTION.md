# Arcticons attribution

The three launcher utility glyphs are derived from the Arcticons icon pack.

- Upstream: https://github.com/Arcticons-Team/Arcticons
- Pinned commit: `90a4343510f35e33421f0a41df5debc29c3604d1`
- Source directory: `icons/white/`
- Icon artwork license: [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/), as stated by the upstream README.
- Repository code license: GPL-3.0 (the upstream LICENSE is retained beside
  these assets).

The source SVGs are retained unchanged. Each is rasterized once at 256x256
with `rsvg-convert -w 256 -h 256` into the corresponding Android
`res/drawable-nodpi/` PNG. The launcher supplies the colored tile and its
single 22% rounded mask; it does not alter the source path geometry or stroke
weight.

All three utility glyphs are centered with 24% inner padding on each edge.
The outer tile size and 22% corner mask are retained; the source SVG geometry
and stroke weight are unchanged.
