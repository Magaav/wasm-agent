#!/usr/bin/env python3
"""Build the opt-in single-face terminal font, offline (fonttools==4.68.0).

Only the release maintainer needs these inputs. No installer runs this script.
Use --sources DIR to point at a flat directory with the pinned donor fonts.
"""
import argparse
import hashlib
import io
import json
from pathlib import Path

import fontTools
from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.cu2quPen import Cu2QuPen
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.pens.transformPen import TransformPen
from fontTools.pens.ttGlyphPen import TTGlyphPen
from fontTools.ttLib import TTFont

HERE = Path(__file__).resolve().parent
BASE = HERE.parent / 'fonts'
DATA = Path('/usr/share/fonts')
# File bytes, not family names: fontconfig fallback varies by machine.
SOURCES = {
    BASE / 'JetBrainsMono-Regular.ttf': 'a0bf60ef0f83c5ed4d7a75d45838548b1f6873372dfac88f71804491898d138f',
    BASE / 'waIcons-Regular.ttf': 'b954c7b031dd36e78f3682a5923775b67fd9c71c05c00f7196e046b373b9ac8b',
    DATA / 'Adwaita/AdwaitaMono-Regular.ttf': 'ffc549b7fc28057d624086111f1ba0b1f752d2d7ff7c5363dfa064e4dca17d47',
    DATA / 'noto/NotoSansSymbols-Regular.ttf': 'd0e98e9a2c046594c5021437273943be7e79e0fd980fde125279e22302212595',
    DATA / 'noto-cjk/NotoSansCJK-Regular.ttc': 'b76b0433203017ca80401b2ee0dd69350349871c4b19d504c34dbdd80541690a',
}
# The independent release check derives the rain alphabet and spinner from Rust/Lua.
MARKS = '✻✶✳✷✸✹✺✦✧•·⏺⎿❯✔✓✗⧉↵─█░▒▓●'
ALIEN = '⏃⏚☊⎅⟒⎎☌⊑⟟⟊☍⌰⋔⋏⍜⌿⍾⍀⌇⏁⎍⎐⍙⌖⊬⋉'


def load(archive):
    for path, digest in SOURCES.items():
        if archive and path.parent != BASE:
            path = archive / path.name
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != digest:
            raise SystemExit(f'pin mismatch: {path}')
        yield TTFont(io.BytesIO(data), fontNumber=0, recalcTimestamp=False)


def outline(font, name, icon):
    # Flatten references BEFORE moving between fonts. Flattening after the copy
    # could resolve a composite against unrelated glyphs with the same name.
    source = font.getGlyphSet()
    drawing = DecomposingRecordingPen(source)
    source[name].draw(drawing)
    bounds = BoundsPen(None)
    drawing.replay(bounds)
    left, bottom, right, top = bounds.bounds
    scale = 1000 / font['head'].unitsPerEm
    if icon:
        # Preserve the purpose-built right bearing, not a centred square.
        dx = dy = 0
    else:
        # Use one scale for both axes. Retain the donor baseline and bearings
        # for narrow kana, including the distinction between small and full forms.
        advance = source[name].width
        scale = min(scale, 600 / max(advance, 2 * right - advance, advance - 2 * left),
                    1020 / max(1, top), 300 / max(1, -bottom))
        dx, dy = (600 - advance * scale) / 2, 0
    pen = TTGlyphPen(None)
    out = pen
    if 'CFF ' in font:
        out = Cu2QuPen(pen, max_err=0.5, reverse_direction=True)
    drawing.replay(TransformPen(out, (scale, 0, 0, scale, dx, dy)))
    glyph = pen.glyph()
    glyph.recalcBounds(None)
    return glyph


def build(archive):
    base, icons, *donors = load(archive)
    required = set(map(ord, MARKS + ALIEN)) | set(range(0xff66, 0xff9e)) | set(icons.getBestCmap())
    missing = required - base.getBestCmap().keys()
    for donor in [icons, *donors]:
        cmap = donor.getBestCmap()
        for cp in sorted(missing.intersection(cmap)):
            name = f'wa{cp:05X}'
            glyph = outline(donor, cmap[cp], donor is icons)
            base['glyf'][name] = glyph
            base['hmtx'][name] = (600, glyph.xMin)
            for table in base['cmap'].tables:
                if table.isUnicode() and (table.format == 12 or cp < 0x10000):
                    table.cmap[cp] = name
            missing.remove(cp)
    if missing:
        raise SystemExit(f'uncovered code points: {sorted(missing)}')
    copyrights = '\n'.join(f['name'].getDebugName(0) for f in [base, icons, *donors])
    names = base['name']
    # The stock family, vendor, URLs and reserved names never identify the derivative.
    names.names = [rec for rec in names.names if rec.nameID >= 256]
    for key, value in {
        0: copyrights,
        1: 'WA Mono', 2: 'Regular', 3: '1.000;WA;WAMono-Regular', 4: 'WA Mono Regular',
        5: 'Version 1.000', 6: 'WAMono-Regular',
        13: 'SIL Open Font License 1.1; icon outlines under MIT. See LICENSE.txt.',
        14: 'https://openfontlicense.org/',
    }.items():
        names.setName(value, key, 3, 1, 0x409)
    base['head'].fontRevision = 1.0
    base['OS/2'].achVendID = 'NONE'
    base['OS/2'].recalcUnicodeRanges(base)
    stream = io.BytesIO()
    base.save(stream)
    return stream.getvalue()


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--sources', type=Path)
    cli.add_argument('--check', action='store_true')
    args = cli.parse_args()
    if fontTools.__version__ != '4.68.0':
        cli.error('rebuilds require fonttools==4.68.0')
    profile = json.loads((HERE / 'profile.json').read_text())
    colors = ['background=' + profile['background'], 'foreground=' + profile['foreground'],
              'cursor=' + profile['cursor']]
    colors.extend(f'color{i}={color}' for i, color in enumerate(profile['ansi']))
    for filename, data in [('WA-Mono-Regular.ttf', build(args.sources)),
                           ('colors.properties', ('\n'.join(colors) + '\n').encode())]:
        path = HERE / filename
        if args.check:
            if data != path.read_bytes():
                raise SystemExit(f'asset drift: {path}')
        else:
            path.write_bytes(data)
        print(f'{path.name}: {len(data)} bytes, sha256 {hashlib.sha256(data).hexdigest()}')


if __name__ == '__main__':
    main()
