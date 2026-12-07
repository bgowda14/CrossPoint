#!/usr/bin/env python3
"""Draws assets/social.png, the picture GitHub shows when the repository is shared. Needs Pillow."""
import os
from PIL import Image, ImageDraw, ImageFont
W, H, S = 1280, 640, 2
im = Image.new("RGB", (W * S, H * S), "#16181B"); d = ImageDraw.Draw(im)
def arrow(points, color, x, y, k): d.polygon([((x + px * k) * S, (y + py * k) * S) for px, py in points], fill=color)
arrow([(0, 38), (40, 0), (40, 25), (108, 25), (108, 51), (40, 51), (40, 76)], "#F2F3F5", 561, 100, 1)
arrow([(158, 80), (117, 41), (117, 66), (50, 66), (50, 92), (117, 92), (117, 118)], "#8577C2", 561, 100, 1)
def text(y, words, size, color, face=1):
    f = ImageFont.truetype("/System/Library/Fonts/HelveticaNeue.ttc", size * S, index=face)
    d.text((W * S / 2, y * S), words, font=f, fill=color, anchor="mm")
text(305, "CrossPoint", 104, "#F2F3F5")
text(410, "Switch agents. Keep your context.", 42, "#B9B0E8", 0)
text(520, "Claude Code  ↔  Codex  ·  your own subscriptions  ·  macOS", 26, "#8B9199", 0)
out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "assets/social.png")
im.resize((W, H), Image.LANCZOS).save(out, optimize=True); print(out)
