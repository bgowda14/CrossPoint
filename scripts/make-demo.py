#!/usr/bin/env python3
"""Draws assets/demo.gif. The words are from a live run of scripts/test-live-switch.sh (6 December 2026), shortened; waiting times are cut.
It is a drawing of that run, not a screen recording, and the picture says so. Needs Pillow."""
import os
from PIL import Image, ImageDraw, ImageFont
W, H, L = 1000, 400, 25
f = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 16); b = ImageFont.truetype("/System/Library/Fonts/Menlo.ttc", 16, index=1)
INK, SOFT, PURPLE, BG, BAR = "#2B2F33", "#7A8087", "#6C5DB0", "#FBFBFC", "#ECEDEF"
scenes = [
 ("Claude Code", INK, [
   ("> ", "Money is Decimal, never float. Round each share up. The page must look like this picture."),
   ("", "Confirmed: \"Split It\" title, three fields, orange button. Nothing written yet."),
   ("> ", "/crosspoint:switch codex"),
   ("c", "This conversation is now in Codex too, with your messages, images and files."),
   ("c", "Codex is waiting for you there.")]),
 ("Codex", PURPLE, [
   ("> ", "Build what we agreed."),
   ("", "Implemented tipcalc/core.py, Decimal only, shares rounded up. Page matches the picture."),
   ("> ", "One more decision: the tip may never be above 40 percent."),
   ("", "split_bill now raises ValueError above 40%. All 8 tests pass.")]),
 ("Claude Code, the same conversation", INK, [
   ("> ", "What did I decide in Codex, and did the tests pass?"),
   ("c", "CrossPoint: Claude has the project back, with everything from Codex."),
   ("", "The tip may never be above 40 percent; split_bill raises ValueError above that."),
   ("", "Codex reported all 8 tests passing. I haven't re-run them.")])]
frames, times = [], []
def wrap(t, n=92):
    out, cur = [], ""
    for w in t.split(" "):
        if len(cur) + len(w) + 1 > n: out.append(cur); cur = w
        else: cur = (cur + " " + w).strip()
    return out + [cur]
def draw(title, color, done, typing=None):
    im = Image.new("RGB", (W, H), BG); d = ImageDraw.Draw(im)
    d.rectangle((0, 0, W, 46), fill=BAR); d.rectangle((0, 46, W, 49), fill=color); d.text((24, 13), title, font=b, fill=color)
    y = 76
    for kind, text in done + ([typing] if typing else []):
        for i, line in enumerate(wrap(text)):
            if kind == "> ": d.text((24, y), ">" if i == 0 else " ", font=b, fill=color); d.text((46, y), line, font=b, fill=INK)
            else: d.text((46, y), line, font=f, fill=PURPLE if kind == "c" else SOFT)
            y += L
        y += 12
    d.text((24, H - 34), "Drawn from a live run. Wording shortened, waiting times cut.", font=f, fill="#A5AAB0")
    return im
for title, color, lines in scenes:
    done = []
    for kind, text in lines:
        if kind == "> ":
            for n in range(0, len(text), 6): frames.append(draw(title, color, done, (kind, text[:n] + "▌"))); times.append(70)
        done.append((kind, text)); frames.append(draw(title, color, done)); times.append(900)
    times[-1] = 2600
out = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "assets/demo.gif")
p = [x.quantize(24) for x in frames]
p[0].save(out, save_all=True, append_images=p[1:], duration=times, loop=0, optimize=True)
frames[-1].save("/tmp/demo-last.png") if os.environ.get("DEMO_CHECK") else None
print(out, os.path.getsize(out) // 1024, "KB", sum(times) / 1000, "s")
