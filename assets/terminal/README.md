# WA Mono — portable terminal profile v1

`profile.json` records the reference terminal colors, not the app’s own 24-bit
styles. The `ansi` entries are the eight regular colors then the eight bright
colors. The face and `LICENSE.txt` must travel together. This is an opt-in
alternative for terminals such as Termux that take one `font.ttf`. It does
not replace JetBrains Mono, wa Icons, an OS fallback chain, or the current
Linux desktop profile. It covers WA’s vocabulary, not every script in a chat.

## Rebuilding, offline

Use an isolated Python environment with `fonttools==4.68.0`. The checked-in
text and icon sources are under `assets/fonts`. The remaining donors are:

| filename | release used | source package (Arch) |
| --- | --- | --- |
| `AdwaitaMono-Regular.ttf` | 34.8.0 | `adwaita-fonts 51.0-2` |
| `NotoSansSymbols-Regular.ttf` | 2.003 | `noto-fonts 1:2026.12.01-1` |
| `NotoSansCJK-Regular.ttc` | 2.004, face 0 | `noto-fonts-cjk 20240730-1` |

`python assets/terminal/build.py --sources /path/to/these/three/files --check`
verifies the pinned hashes and rebuilds in memory. Without `--sources` the
script reads the standard Arch paths. Without `--check` it writes the TTF in
this directory. It never registers a font or edits a terminal configuration.

`node tests/test-wa-fonts.mjs` checks the actual cmap, advances, bounds and
names without a generator, locally installed font or network connection.
