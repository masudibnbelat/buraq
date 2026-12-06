# Location: tools/gen_animal_stickers.py
"""Generate animated WebP sticker packs for Tabut: cats + mice.

Flat vector-style faces (like assets/stickers/default/*.png):
simple round face, bold expressions, transparent background.
  cats: orange/ginger round face, pointy triangle ears (pink inner), whiskers
  mice: grey round face, BIG round ears (pink inner), small nose, whiskers

Each sticker: 8 frames, 256x256, RGBA, ~120 ms/frame, loop forever.
Animation is driven by a per-frame phase t in [0, 1). The main
motion uses cos(2*pi*t) (not sin) so frame 0 and frame 4 genuinely
differ -- sin(2*pi*t) is 0 at both t=0 and t=0.5.

Run:  python3 tools/gen_animal_stickers.py
Output: assets/stickers/cats/*.webp, assets/stickers/mice/*.webp
"""
import math
import os
from pathlib import Path

from PIL import Image, ImageDraw

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "assets" / "stickers"
SIZE = 256
FRAMES = 8
DURATION_MS = 120
CX, CY, R = 128, 140, 80  # face centre / radius (reads at 140px in chat)

# --- palette ---------------------------------------------------------------
GINGER = (255, 158, 44, 255)       # cat face
GINGER_DARK = (214, 110, 0, 255)   # cat outline / ears
CAT_PINK = (255, 170, 180, 255)    # cat inner ear
MOUSE_GREY = (189, 189, 189, 255)  # mouse face
MOUSE_DARK = (158, 158, 158, 255)  # mouse ears
MOUSE_PINK = (248, 187, 208, 255)  # mouse inner ear
INK = (33, 33, 33, 255)
NOSE_PINK = (255, 110, 140, 255)
BLUSH = (255, 150, 170, 255)
RED = (235, 60, 70, 255)
HEART_RED = (255, 70, 90, 255)
TEAR_BLUE = (79, 195, 247, 255)
WHITE = (255, 255, 255, 255)
MOUTH_DARK = (123, 31, 31, 255)
TONGUE = (255, 120, 130, 255)


def overlay(base):
    """A transparent layer to draw semi-transparent bits on."""
    return Image.new("RGBA", base.size, (0, 0, 0, 0))


def draw_heart(d, cx, cy, s, fill):
    """Heart centred at (cx, cy), roughly s px tall: two circles + triangle."""
    r = s * 0.36
    d.ellipse([cx - r - s * 0.28, cy - s * 0.42, cx - s * 0.28 + r, cy - s * 0.42 + 2 * r], fill=fill)
    d.ellipse([cx + s * 0.28 - r, cy - s * 0.42, cx + s * 0.28 + r, cy - s * 0.42 + 2 * r], fill=fill)
    d.polygon([(cx - s * 0.62, cy - s * 0.12), (cx + s * 0.62, cy - s * 0.12),
               (cx, cy + s * 0.62)], fill=fill)


def draw_heart_alpha(base, cx, cy, s, rgb, alpha):
    ov = overlay(base)
    draw_heart(ImageDraw.Draw(ov), cx, cy, s, rgb + (alpha,))
    base.alpha_composite(ov)


def draw_z(d, x, y, s, fill, width=4):
    """A 'Z' drawn with lines (no font dependency)."""
    d.line([(x, y), (x + s, y)], fill=fill, width=width)
    d.line([(x + s, y), (x, y + s)], fill=fill, width=width)
    d.line([(x, y + s), (x + s, y + s)], fill=fill, width=width)


def draw_tear(d, cx, cy, s, fill):
    """Teardrop: round bottom, pointy top."""
    d.ellipse([cx - s * 0.45, cy - s * 0.1, cx + s * 0.45, cy + s * 0.8], fill=fill)
    d.polygon([(cx - s * 0.45, cy), (cx + s * 0.45, cy), (cx, cy - s * 0.75)], fill=fill)


def whiskers(d, cx, cy, side_len=34):
    """3 whiskers per cheek, thin dark-grey lines."""
    col = (90, 90, 90, 255)
    for dy, tilt in ((-8, -7), (2, 0), (12, 7)):
        d.line([(cx - R + 8, cy + dy), (cx - R - side_len, cy + dy + tilt)], fill=col, width=2)
        d.line([(cx + R - 8, cy + dy), (cx + R + side_len, cy + dy + tilt)], fill=col, width=2)


def blush(base, cx, cy):
    ov = overlay(base)
    od = ImageDraw.Draw(ov)
    for sx in (-1, 1):
        od.ellipse([cx + sx * 58 - 11, cy + 16, cx + sx * 58 + 11, cy + 34], fill=BLUSH[:3] + (150,))
    base.alpha_composite(ov)


# --- base faces ------------------------------------------------------------
def base_face(animal, dx=0, dy=0):
    """Transparent canvas with the animal's ears + face, shifted by (dx, dy)."""
    im = Image.new("RGBA", (SIZE, SIZE), (0, 0, 0, 0))
    d = ImageDraw.Draw(im)
    cx, cy = CX + dx, CY + dy
    if animal == "cat":
        # Pointy triangle ears (behind the face).
        for sx in (-1, 1):
            tip = (cx + sx * 62, cy - R - 28)
            outer = (cx + sx * 78, cy - R + 22)
            inner = (cx + sx * 18, cy - R + 8)
            d.polygon([tip, outer, inner], fill=GINGER)
            d.polygon([tip, outer, inner], outline=GINGER_DARK)
            # Pink inner ear, smaller triangle.
            d.polygon([(cx + sx * 56, cy - R - 8),
                       (cx + sx * 62, cy - R + 14),
                       (cx + sx * 32, cy - R + 2)], fill=CAT_PINK)
        d.ellipse([cx - R, cy - R, cx + R, cy + R], fill=GINGER, outline=GINGER_DARK, width=4)
    else:  # mouse: BIG round ears
        for sx in (-1, 1):
            ex, ey, er = cx + sx * 62, cy - R + 12, 38
            d.ellipse([ex - er, ey - er, ex + er, ey + er], fill=MOUSE_DARK, outline=(120, 120, 120, 255), width=3)
            ir = 23
            d.ellipse([ex - ir, ey - ir, ex + ir, ey + ir], fill=MOUSE_PINK)
        d.ellipse([cx - R, cy - R, cx + R, cy + R], fill=MOUSE_GREY, outline=(120, 120, 120, 255), width=4)
    return im, d, cx, cy


def eyes_open(d, cx, cy, r=11):
    for sx in (-1, 1):
        ex = cx + sx * 32
        d.ellipse([ex - r, cy - 12 - r, ex + r, cy - 12 + r], fill=INK)
        d.ellipse([ex - r * 0.35, cy - 12 - r * 0.55, ex + r * 0.15, cy - 12 - r * 0.05], fill=WHITE)


def eyes_happy(d, cx, cy):
    """Closed happy eyes: upward arcs (∩)."""
    for sx in (-1, 1):
        ex = cx + sx * 32
        d.arc([ex - 15, cy - 22, ex + 15, cy + 2], 180, 360, fill=INK, width=5)


def eyes_closed_soft(d, cx, cy):
    """Closed sleepy eyes: gentle downward arcs (∪)."""
    for sx in (-1, 1):
        ex = cx + sx * 32
        d.arc([ex - 14, cy - 18, ex + 14, cy + 6], 0, 180, fill=INK, width=4)


def nose_mouth(d, cx, cy, mouth="smile"):
    """Small pink nose + mouth variant."""
    d.polygon([(cx - 9, cy + 8), (cx + 9, cy + 8), (cx, cy + 17)], fill=NOSE_PINK)
    if mouth == "smile":
        d.arc([cx - 18, cy + 16, cx + 18, cy + 40], 0, 180, fill=INK, width=4)
    elif mouth == "open_smile":
        d.ellipse([cx - 16, cy + 16, cx + 16, cy + 38], fill=MOUTH_DARK)
        d.ellipse([cx - 10, cy + 26, cx + 10, cy + 38], fill=TONGUE)
    elif mouth == "frown":
        d.arc([cx - 16, cy + 26, cx + 16, cy + 48], 180, 360, fill=INK, width=4)
    elif mouth == "o":
        d.ellipse([cx - 8, cy + 22, cx + 8, cy + 38], fill=MOUTH_DARK)
    elif mouth == "flat":
        d.line([(cx - 10, cy + 30), (cx + 10, cy + 30)], fill=INK, width=4)


# --- one frame per (animal, expression) ------------------------------------
def frame(animal, expr, t):
    """t in [0, 1): phase of the animation."""
    a = 2 * math.pi * t
    if expr == "happy":
        dy = int(-7 * math.cos(a))
        im, d, cx, cy = base_face(animal, dy=dy)
        eyes_happy(d, cx, cy)
        nose_mouth(d, cx, cy, "smile")
        whiskers(d, cx, cy)
        blush(im, cx, cy)
    elif expr == "laugh":
        dx = int(3 * math.sin(a + 0.6))
        dy = int(-6 * math.cos(a))
        im, d, cx, cy = base_face(animal, dx=dx, dy=dy)
        eyes_happy(d, cx, cy)
        # Open laughing mouth, height pulsing with the bounce.
        mh = 26 + int(6 * math.cos(a))
        d.ellipse([cx - 20, cy + 14, cx + 20, cy + 14 + mh], fill=MOUTH_DARK)
        d.ellipse([cx - 12, cy + 14 + mh - 12, cx + 12, cy + 14 + mh], fill=TONGUE)
        d.polygon([(cx - 9, cy + 8), (cx + 9, cy + 8), (cx, cy + 15)], fill=NOSE_PINK)
        whiskers(d, cx, cy)
        blush(im, cx, cy)
    elif expr == "love":
        dy = int(-3 * math.cos(a))
        im, d, cx, cy = base_face(animal, dy=dy)
        # Heart-shaped eyes.
        for sx in (-1, 1):
            draw_heart(d, cx + sx * 32, cy - 12, 30, HEART_RED)
        nose_mouth(d, cx, cy, "open_smile")
        whiskers(d, cx, cy)
        # Two small hearts floating upward, rising + fading with t.
        for i, sx in enumerate((-1, 1)):
            tt = (t + i * 0.5) % 1.0
            hx = cx + sx * 62
            hy = int(78 - tt * 46)
            draw_heart_alpha(im, hx, hy, 20 + int(tt * 8), (255, 90, 110), int(255 * (1 - tt)))
    elif expr == "sleepy":
        dy = int(3 * math.cos(a))
        im, d, cx, cy = base_face(animal, dy=dy)
        eyes_closed_soft(d, cx, cy)
        nose_mouth(d, cx, cy, "flat")
        whiskers(d, cx, cy)
        # A "Z" rising from the head and fading (drawn with lines).
        ov = overlay(im)
        od = ImageDraw.Draw(ov)
        tt = t
        zx, zy = cx + 52, int(58 - tt * 34)
        draw_z(od, zx, zy, 20, (120, 140, 200, int(230 * (1 - tt))), width=4)
        im.alpha_composite(ov)
    elif expr == "angry":
        dx = int(4 * math.cos(a))
        im, d, cx, cy = base_face(animal, dx=dx)
        eyes_open(d, cx, cy, r=10)
        # Angled angry eyebrows (inner ends low).
        for sx in (-1, 1):
            ex = cx + sx * 32
            d.line([(ex - 15, cy - 34), (ex + 15, cy - 24)] if sx < 0 else
                   [(ex - 15, cy - 24), (ex + 15, cy - 34)], fill=INK, width=5)
        nose_mouth(d, cx, cy, "frown")
        whiskers(d, cx, cy)
        # Anger mark: small red cross-puff above the head, pulsing.
        s = 5 + int(2 * math.cos(a))
        px, py = cx + 58, cy - R + 6
        d.line([(px - s, py), (px + s, py)], fill=RED, width=4)
        d.line([(px, py - s), (px, py + s)], fill=RED, width=4)
    elif expr == "cry":
        im, d, cx, cy = base_face(animal)
        eyes_happy(d, cx, cy)
        nose_mouth(d, cx, cy, "frown")
        whiskers(d, cx, cy)
        # Tears falling from the eyes, growing + dropping with t.
        for sx in (-1, 1):
            ex = cx + sx * 32
            tt = t
            ty = int(cy + 2 + tt * 52)
            ts = 12 + int(tt * 8)
            ov = overlay(im)
            draw_tear(ImageDraw.Draw(ov), ex, ty, ts, TEAR_BLUE[:3] + (int(255 * (1 - tt * 0.4)),))
            im.alpha_composite(ov)
    elif expr == "wow":
        # Eyes widen with sin(pi*t): 0 at t=0, widest mid-loop.
        grow = math.sin(math.pi * t)
        dy = int(-3 * math.cos(a))
        im, d, cx, cy = base_face(animal, dy=dy)
        eyes_open(d, cx, cy, r=int(10 + 7 * grow))
        nose_mouth(d, cx, cy, "o")
        whiskers(d, cx, cy)
        blush(im, cx, cy)
    elif expr == "party":
        dy = int(-6 * math.cos(a))
        im, d, cx, cy = base_face(animal, dy=dy)
        # Party hat: striped triangle + pompom, bobbing with the face.
        hx, hy = cx, cy - R - 6
        d.polygon([(hx - 26, hy + 22), (hx + 26, hy + 22), (hx + 6, hy - 30)], fill=(255, 200, 40, 255))
        d.polygon([(hx - 26, hy + 22), (hx + 26, hy + 22), (hx + 6, hy - 30)], outline=INK)
        d.line([(hx - 14, hy + 2), (hx + 16, hy - 2)], fill=RED, width=5)
        d.line([(hx - 6, hy - 12), (hx + 10, hy - 15)], fill=(80, 180, 255, 255), width=5)
        d.ellipse([hx - 2, hy - 40, hx + 14, hy - 24], fill=RED)
        eyes_happy(d, cx, cy)
        nose_mouth(d, cx, cy, "open_smile")
        whiskers(d, cx, cy)
        # Confetti dots falling (wrap around) with t.
        ov = overlay(im)
        od = ImageDraw.Draw(ov)
        cols = [(255, 80, 80, 255), (80, 180, 255, 255), (120, 220, 100, 255),
                (255, 200, 40, 255), (200, 120, 255, 255), (255, 140, 200, 255)]
        for i in range(6):
            fx = 30 + i * 38 + (10 if i % 2 else -6)
            fy = int((20 + i * 28 + t * 90) % 210)
            od.ellipse([fx - 4, fy - 4, fx + 4, fy + 4], fill=cols[i])
        im.alpha_composite(ov)
    else:
        raise ValueError(expr)
    return im


PACKS = {
    "cats": ["happy", "laugh", "love", "sleepy", "angry", "cry"],
    "mice": ["happy", "laugh", "love", "wow", "sleepy", "party"],
}


def main():
    results = []
    for pack, names in PACKS.items():
        outdir = OUT / pack
        outdir.mkdir(parents=True, exist_ok=True)
        for name in names:
            frames = [frame("cat" if pack == "cats" else "mouse", name, i / FRAMES)
                      for i in range(FRAMES)]
            path = outdir / f"{name}.webp"
            frames[0].save(path, save_all=True, append_images=frames[1:],
                           duration=DURATION_MS, loop=0)
            results.append(path)
    verify(results)


def verify(paths):
    print(f"{'file':<42}{'frames':>7}{'size':>8}  mode")
    for p in paths:
        im = Image.open(p)
        n = getattr(im, "n_frames", 1)
        # Frames must actually differ: frame 0 vs frame 4.
        im.seek(0)
        f0 = im.copy().tobytes()
        im.seek(4)
        f4 = im.copy().tobytes()
        kb = p.stat().st_size / 1024
        assert im.format == "WEBP", p
        assert n >= 6, (p, n)
        assert im.size == (SIZE, SIZE), (p, im.size)
        assert im.mode == "RGBA", (p, im.mode)
        assert p.stat().st_size > 2048, (p, p.stat().st_size)
        assert f0 != f4, f"{p}: frames 0 and 4 identical!"
        print(f"{str(p.relative_to(ROOT)):<42}{n:>7}{kb:>7.1f}K  {im.mode}")
    print(f"OK: {len(paths)} animated stickers verified.")


if __name__ == "__main__":
    main()
