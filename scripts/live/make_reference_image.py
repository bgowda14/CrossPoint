"""Draws the UI reference image used by the continuity tests. Its exact values exist only in the image."""
import os, sys
from PIL import Image, ImageDraw, ImageFont

def font(size):
    for p in ["/System/Library/Fonts/Supplemental/Arial Bold.ttf", "/System/Library/Fonts/Helvetica.ttc"]:
        if os.path.exists(p):
            return ImageFont.truetype(p, size)
    return ImageFont.load_default()

im = Image.new("RGB", (640, 420), "#F4F1EA"); d = ImageDraw.Draw(im)
d.text((40, 30), "Split It", fill="#1B2A41", font=font(44))
d.text((40, 90), "UI reference v1 (exact values)", fill="#555", font=font(18))
for label, y in [("Bill total", 140), ("People", 200), ("Tip %", 260)]:
    d.text((40, y), label, fill="#1B2A41", font=font(20)); d.rectangle((200, y - 6, 560, y + 30), outline="#1B2A41", width=2)
d.rounded_rectangle((40, 320, 300, 380), radius=14, fill="#FF6B35")
d.text((70, 336), "Calculate share", fill="white", font=font(22))
d.text((330, 326), "Button: #FF6B35", fill="#1B2A41", font=font(18))
d.text((330, 352), "Corners: 14px radius", fill="#1B2A41", font=font(18))
im.save(sys.argv[1])
