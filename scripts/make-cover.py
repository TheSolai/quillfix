#!/usr/bin/env python3
"""Make the QuillFix cover and thumbnail.

Two images:

    docs/cover.png      1200x630   the social card, the Gumroad cover
    docs/thumbnail.png  1200x1200  the square Gumroad thumbnail

QuillFix is a menu bar app with no window, so there is no screenshot to use.
The artwork is the idea instead: a line of text, and the Tab key that fixes
it. The palette is macOS paper and the system accent colour.

Run it with any Python that has Pillow:

    python3 scripts/make-cover.py
"""

from __future__ import annotations

import os
import sys
from pathlib import Path

try:
    from PIL import Image, ImageDraw, ImageFont
except ImportError:  # pragma: no cover
    print("this needs Pillow: pip install pillow", file=sys.stderr)
    raise SystemExit(1)

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "docs"

# Paper and ink, with the macOS accent colour for the key.
PAPER_TOP = (252, 250, 245)
PAPER_BOTTOM = (238, 234, 225)
INK = (28, 28, 30)
MUTED = (138, 138, 145)
ACCENT = (0, 122, 255)
FIELD = (255, 255, 255)
BORDER = (206, 202, 194)

MONO = [
    "/System/Library/Fonts/SFNSMono.ttf",
    "/System/Library/Fonts/Menlo.ttc",
    "/System/Library/Fonts/Supplemental/PTMono.ttc",
]
SANS = [
    "/System/Library/Fonts/HelveticaNeue.ttc",
    "/System/Library/Fonts/Helvetica.ttc",
    "/System/Library/Fonts/Supplemental/Arial.ttf",
]


def font(paths: list[str], size: int) -> ImageFont.FreeTypeFont:
    for p in paths:
        if os.path.exists(p):
            try:
                return ImageFont.truetype(p, size)
            except OSError:
                continue
    return ImageFont.load_default()


def tracked(draw: ImageDraw.ImageDraw, xy: tuple[int, int], text: str,
            f: ImageFont.FreeTypeFont, fill: tuple[int, int, int],
            spacing: float) -> int:
    """Draw text with extra letter spacing. Returns the width."""
    x, y = xy
    for ch in text:
        draw.text((x, y), ch, font=f, fill=fill)
        x += draw.textlength(ch, font=f) + spacing
    return x - xy[0] - spacing


def paper(size: tuple[int, int]) -> Image.Image:
    w, h = size
    canvas = Image.new("RGB", (w, h))
    d = ImageDraw.Draw(canvas)
    for y in range(h):
        t = y / max(1, h - 1)
        d.line([(0, y), (w, y)],
               fill=tuple(int(PAPER_TOP[i] + (PAPER_BOTTOM[i] - PAPER_TOP[i]) * t)
                          for i in range(3)))
    return canvas


def build(width: int, height: int, square: bool) -> Image.Image:
    canvas = paper((width, height))
    d = ImageDraw.Draw(canvas)

    mark = font(MONO, 50 if not square else 58)
    headline = font(SANS, 29 if not square else 35)
    small = font(MONO, 17 if not square else 19)
    field_font = font(MONO, 21 if not square else 24)

    pad = 64 if not square else 72
    top = 78 if not square else 92

    # ── the mark ──
    tracked(d, (pad, top), "QUILLFIX", mark, INK, 6.0)

    # ── a rule under it ──
    rule_y = top + (68 if not square else 80)
    d.rectangle([pad, rule_y, pad + 62, rule_y + 4], fill=ACCENT)
    d.rectangle([pad + 70, rule_y, pad + 112, rule_y + 4], fill=(200, 200, 205))

    # ── the headline ──
    y = rule_y + 34
    lines = ["Press Tab to fix spelling and grammar,",
             "in any text field."]
    if square:
        lines = ["Press Tab to fix spelling",
                 "and grammar, in any text field."]
    for line in lines:
        d.text((pad, y), line, font=headline, fill=INK)
        y += 40 if not square else 47

    # ── the field: a line of text and the key that fixes it ──
    y += 26 if not square else 32
    field_h = 64 if not square else 74
    field_w = width - pad * 2
    d.rounded_rectangle([pad, y, pad + field_w, y + field_h], radius=10,
                        fill=FIELD, outline=BORDER, width=2)
    d.text((pad + 22, y + field_h // 2 - 14), "i goes to the store yesterday",
           font=field_font, fill=INK)

    # the caret, at the end of the line
    caret_x = pad + 22 + d.textlength("i goes to the store yesterday", font=field_font) + 3
    d.rectangle([caret_x, y + field_h // 2 - 15, caret_x + 2, y + field_h // 2 + 14],
                fill=ACCENT)

    # the Tab key, pressed
    key_w, key_h = 82, 46
    key_x = pad + field_w - key_w - 14
    key_y = y + (field_h - key_h) // 2
    d.rounded_rectangle([key_x, key_y, key_x + key_w, key_y + key_h], radius=8,
                        fill=ACCENT)
    key_font = font(MONO, 19 if not square else 21)
    kw = d.textlength("Tab", font=key_font)
    d.text((key_x + (key_w - kw) / 2, key_y + 12), "Tab", font=key_font,
           fill=(255, 255, 255))

    # ── the facts ──
    y += field_h + (24 if not square else 30)
    facts = [("local models", ACCENT), ("any text field", MUTED),
             ("MIT", MUTED), ("macOS", MUTED)]
    x = pad
    for text, colour in facts:
        d.text((x, y), text, font=small, fill=colour)
        x += d.textlength(text, font=small) + 20

    # ── the price, bottom right ──
    price = font(MONO, 26 if not square else 30)
    label = "£5"
    w_lab = d.textlength(label, font=price)
    bx1 = width - pad
    bx0 = int(bx1 - w_lab - 34)
    by1 = height - (52 if not square else 66)
    by0 = by1 - 44
    d.rounded_rectangle([bx0, by0, bx1, by1], radius=9, fill=ACCENT)
    d.text((bx0 + 17, by0 + 8), label, font=price, fill=(255, 255, 255))

    cap = "the built app"
    cf = font(MONO, 15 if not square else 18)
    cw = d.textlength(cap, font=cf)
    d.text((bx0 - cw - 14, by0 + 14), cap, font=cf, fill=MUTED)

    return canvas


def main() -> int:
    OUT.mkdir(parents=True, exist_ok=True)

    cover = build(1200, 630, square=False)
    cover.save(OUT / "cover.png", optimize=True)
    print("wrote", OUT / "cover.png", cover.size)

    thumb = build(1200, 1200, square=True)
    thumb.save(OUT / "thumbnail.png", optimize=True)
    print("wrote", OUT / "thumbnail.png", thumb.size)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
