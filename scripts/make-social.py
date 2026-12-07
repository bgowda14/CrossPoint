#!/usr/bin/env python3
"""Draws assets/banner.png (top of the README) and assets/social.png (shown when the repository is shared). Needs Pillow."""
import os
from PIL import Image, ImageDraw, ImageFont
S, ROOT = 2, os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOP = [(0, 38), (40, 0), (40, 25), (108, 25), (108, 51), (40, 51), (40, 76)]
LOW = [(158, 80), (117, 41), (117, 66), (50, 66), (50, 92), (117, 92), (117, 118)]

def card(name, W, H, scale, lines, radius=0):
    im = Image.new("RGBA", (W * S, H * S), (0, 0, 0, 0)); d = ImageDraw.Draw(im)
    d.rounded_rectangle((0, 0, W * S - 1, H * S - 1), radius * S, fill="#15131F")
    top = (H - lines[-1][0] - 20) / 2
    for points, color in ((TOP, "#FF8A5C"), (LOW, "#9B7BFF")):
        d.polygon([((W / 2 - 79 + x) * S, (top + y) * S) for x, y in points], fill=color)
    for y, words, size, color, face in lines:
        f = ImageFont.truetype("/System/Library/Fonts/HelveticaNeue.ttc", size * S, index=face)
        d.text((W * S / 2, (top + y) * S), words, font=f, fill=color, anchor="mm")
    out = os.path.join(ROOT, "assets", name)
    (im.resize((W * scale, H * scale), Image.LANCZOS)).save(out, optimize=True); print(out)

words = [(190, "CrossPoint", 92, "#FFFFFF", 1), (275, "Switch agents. Keep your context.", 38, "#C7B8FF", 0)]
card("banner.png", 1280, 460, 2, words + [(335, "Claude Code and Codex, switching automatically at a usage limit", 26, "#FFB08F", 0)], radius=28)
card("social.png", 1280, 640, 1, words + [(360, "Claude Code and Codex, switching automatically at a usage limit", 26, "#FFB08F", 0)])
