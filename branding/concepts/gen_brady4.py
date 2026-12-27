"""Draw the 3x3 grid of hermit crabs in different shells.

Writes brady-crabs.svg, brady.html, preview.html and app-icon.svg into
this folder, then the app icon files into src-tauri/icons and the web logo
files into priv/static from app-icon.svg (on macOS, when qlmanage, magick
and iconutil are installed).
Run it from anywhere: python3 branding/concepts/gen_brady4.py
"""

import math
import shutil
import subprocess
import tempfile
from pathlib import Path

# output paths, from the repo root
HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
OUT = ROOT / "branding" / "concepts"

NAVY = "#1a2a3a"
W = 200
ROUND = ' stroke-linejoin="round"'
CAP = ' stroke-linecap="round"'
CAPROUND = CAP + ROUND

# ---- svg helpers ----

def num(v):
    return f"{v:.1f}"

def path(d, fill="none", w=2.5, extra=""):
    return f'<path d="{d}" fill="{fill}" stroke="{NAVY}" stroke-width="{w:g}"{extra}/>'

def circle(cx, cy, r, fill, w=4):
    return f'<circle cx="{num(cx)}" cy="{num(cy)}" r="{num(r)}" fill="{fill}" stroke="{NAVY}" stroke-width="{w}"/>'

def ellipse(cx, cy, rx, ry, fill="none", w=2.5, rot=None):
    t = f' transform="rotate({rot} {num(cx)} {num(cy)})"' if rot else ""
    return f'<ellipse cx="{num(cx)}" cy="{num(cy)}" rx="{num(rx)}" ry="{num(ry)}" fill="{fill}" stroke="{NAVY}" stroke-width="{w}"{t}/>'

def spiral(cx, cy, R, turns=2.6, off=0, w=3, extra=""):
    n = int(turns * 50)
    pts = []
    for i in range(n + 1):
        t = i / n
        th = t * turns * 2 * math.pi + off
        r = R * t ** 0.72
        pts.append(f"{num(cx + r * math.cos(th))} {num(cy + r * math.sin(th))}")
    return path("M " + " L ".join(pts), w=w, extra=extra)

def chord(cx, y, w, sag):
    # shallow downward arc, used for shell bands
    return path(f"M {num(cx - w)} {num(y)} Q {num(cx)} {num(y + sag)} {num(cx + w)} {num(y)}")

def shade(col, f=0.76):
    h = col.lstrip('#')
    r, g, b = [int(h[i:i + 2], 16) for i in (0, 2, 4)]
    return '#%02x%02x%02x' % (int(r * f), int(g * f), int(b * f))

def pen(cx, cy, R):
    # point in units of R, and a path segment built from such points
    P = lambda dx, dy: f"{num(cx + dx * R)} {num(cy + dy * R)}"
    return P, lambda cmd, *pts: f" {cmd} " + " ".join(P(*q) for q in pts)

# ---- shells ----

def shell_nautilus(cx, cy, R, col):
    return [circle(cx, cy, R, col),
            spiral(cx, cy, R * 0.94, 2.9, w=4.5, extra=CAP),
            spiral(cx, cy, R * 0.70, 2.6, 0.6, w=2, extra=CAP + ' opacity="0.5"')]

def shell_cone(cx, cy, R, col):
    # Conus: wide base rim, straight cone body, tiered spire above
    P, seg = pen(cx, cy, R)
    bx, by, ry = 0.70 * R, cy + 0.60 * R, 0.26 * R
    side = [(-0.70, 0.60), (-0.37, -0.30), (-0.31, -0.36), (-0.27, -0.54), (-0.21, -0.59),
            (-0.15, -0.75), (-0.09, -0.80), (0.02, -0.92), (0.13, -0.80), (0.19, -0.75),
            (0.27, -0.59), (0.33, -0.54), (0.37, -0.36), (0.43, -0.30), (0.70, 0.60)]
    d = "M " + P(*side[0]) + "".join(seg("L", q) for q in side[1:])
    d += f" A {num(bx)} {num(ry)} 0 0 1 {P(*side[0])} Z"
    p = [f'<g transform="rotate(-8 {num(cx)} {num(cy)})">', path(d, col, 4, ROUND)]
    top = cy - 0.30 * R
    for k in (0.28, 0.56, 0.82):                                  # bands across the body
        p.append(chord(cx, top + k * (by - top), (0.37 * R + (bx - 0.37 * R) * k) * 0.97, 0.09 * R))
    for w, y in [(0.29, -0.34), (0.19, -0.57), (0.10, -0.78)]:    # ledges of the spire
        p.append(chord(cx, cy + y * R, w * R, 0.11 * R))
    p.append(ellipse(cx, by, bx, ry, w=4))                        # base rim, seen at an angle
    p.append(ellipse(cx, by - 0.04 * R, 0.60 * bx, 0.52 * ry))
    return p + ['</g>']

def shell_top(cx, cy, R, col):
    c2 = cx + 0.05 * R
    return [circle(cx, cy + 0.15 * R, R, col),
            circle(c2, cy - 0.55 * R, 0.60 * R, col),
            circle(c2, cy - 0.90 * R, 0.32 * R, col, w=3.5),
            spiral(cx, cy + 0.15 * R, R * 0.6, 2.2, w=2.5, extra=' opacity="0.6"')]

def shell_whelk(cx, cy, R, col):
    # Buccinum: stepped whorl shoulders narrowing to a point, big body whorl below
    P, seg = pen(cx, cy, R)
    d = "M " + P(0.04, -0.98)
    d += "".join(seg("L", q) for q in [(0.16, -0.74), (0.30, -0.56), (0.22, -0.46), (0.52, -0.22), (0.44, -0.12)])
    for bend in [((0.62, 0.12), (0.62, 0.40), (0.50, 0.58)),
                 ((0.40, 0.76), (0.10, 0.84), (-0.28, 0.80)),
                 ((-0.62, 0.76), (-0.82, 0.52), (-0.78, 0.24)),
                 ((-0.75, 0.04), (-0.62, -0.10), (-0.54, -0.14))]:
        d += seg("C", *bend)
    d += "".join(seg("L", q) for q in [(-0.40, -0.30), (-0.24, -0.50), (-0.12, -0.72)]) + " Z"
    p = [path(d, col, 4, ROUND),
         ellipse(cx + 0.40 * R, cy + 0.30 * R, 0.20 * R, 0.30 * R, fill=shade(col), w=3, rot=24)]
    for a, ctl, b in [((-0.54, -0.14), (-0.02, 0.16), (0.44, -0.12)),
                      ((-0.70, 0.46), (0.02, 0.84), (0.50, 0.58)),
                      ((-0.40, -0.30), (-0.06, -0.10), (0.22, -0.46))]:
        p.append(path("M " + P(*a) + seg("Q", ctl, b)))          # whorl shoulders
    return p

def shell_cowrie(cx, cy, R, col):
    P, seg = pen(cx, cy, R)
    return [ellipse(cx, cy, 0.72 * R, 0.95 * R, fill=col, w=4),
            path("M " + P(-0.08, -0.70) + seg("C", (0.30, -0.20), (-0.30, 0.20), (0.08, 0.70)),
                 w=3.5, extra=CAP),
            f'<line x1="{num(cx - 0.5 * R)}" y1="{num(cy + 0.5 * R)}" x2="{num(cx + 0.4 * R)}" '
            f'y2="{num(cy + 0.2 * R)}" stroke="{NAVY}" stroke-width="2" opacity="0.4"/>']

def shell_murex(cx, cy, R, col):
    p = [circle(cx, cy, 0.82 * R, col)]
    for k in range(9):
        a = k / 9 * 2 * math.pi
        c, s = math.cos(a), math.sin(a)
        p.append(f'<line x1="{num(cx + 0.82 * R * c)}" y1="{num(cy + 0.82 * R * s)}" '
                 f'x2="{num(cx + 1.05 * R * c)}" y2="{num(cy + 1.05 * R * s)}" '
                 f'stroke="{NAVY}" stroke-width="4" stroke-linecap="round"/>')
    return p + [spiral(cx, cy, 0.72 * R, 2.4, w=3, extra=' opacity="0.7"')]

def shell_scallop(cx, cy, R, col):
    P, seg = pen(cx, cy, R)
    hinge = cy + 0.60 * R
    p = [path(f"M {num(cx - R)} {num(hinge)} A {num(R)} {num(R)} 0 0 1 {num(cx + R)} {num(hinge)} Z", col, 4, ROUND)]
    for k in range(-3, 4):                                        # ribs
        th = math.radians(270 + k * 22)
        p.append(f'<line x1="{num(cx)}" y1="{num(hinge)}" '
                 f'x2="{num(cx + R * math.cos(th))}" y2="{num(hinge + R * math.sin(th))}" '
                 f'stroke="{NAVY}" stroke-width="2.5"/>')
    return p + [path("M " + P(-0.35, 0.55) + "".join(seg("L", q) for q in
                                                   [(-0.20, 0.85), (0.20, 0.85), (0.35, 0.55)]) + " Z", col, 3.5)]

def shell_spindle(cx, cy, R, col):
    P, seg = pen(cx, cy, R)
    d = ("M " + P(0, -1.15) + seg("C", (0.50, -0.60), (0.45, 0.60), (0, 1.05)) +
         seg("C", (-0.45, 0.60), (-0.50, -0.60), (0, -1.15)) + " Z")
    p = [path(d, col, 4, ROUND)]
    for i in range(1, 6):
        f = i / 6.0
        p.append(chord(cx, cy - R + f * 2.0 * R, (0.42 - abs(f - 0.5) * 0.5) * R, 0.08 * R))
    return p

def shell_icon(cx, cy, R, col, sm=1.0):
    # the nautilus shell with one spiral and heavy lines, for the app icon
    return [circle(cx, cy, R, col, 4 * sm),
            spiral(cx, cy, R * 0.94, 1.3, w=4.2 * sm, extra=CAP)]

def shell_nerite(cx, cy, R, col):
    return ([circle(cx, cy, 0.90 * R, col),
             spiral(cx, cy, 0.80 * R, 2.4, w=3)] +
            [f'<circle cx="{num(cx + dx * R)}" cy="{num(cy + dy * R)}" r="{num(0.08 * R)}" fill="{NAVY}"/>'
             for dx, dy in [(-0.3, 0.2), (0.25, -0.3), (0.15, 0.4), (-0.25, -0.2)]])

SHELLS = [shell_nautilus, shell_cone, shell_top, shell_whelk, shell_cowrie,
          shell_murex, shell_scallop, shell_spindle, shell_nerite]

# ---- crab front ----

def pincer(bx, by, scale, ang, fill, sm=1.0):
    r, a = 21, math.radians(21)
    x1, y1 = r * math.cos(-a), r * math.sin(-a)
    x2, y2 = r * math.cos(a), r * math.sin(a)
    return (f'<g transform="translate({num(bx)},{num(by)}) rotate({ang}) scale({scale:.2f})">'
            f'<path d="M 0 -2 L {num(x1)} {num(y1)} A {r} {r} 0 1 0 {num(x2)} {num(y2)} Z" '
            f'fill="{fill}" stroke="{NAVY}" stroke-width="{num(3.5 * sm)}" stroke-linejoin="round"/></g>')

def eye(ex, ey, closed, sm=1.0):
    if closed:
        return path(f"M {num(ex - 7)} {num(ey)} Q {num(ex)} {num(ey - 5)} {num(ex + 7)} {num(ey)}",
                    w=3.5 * sm, extra=CAP)
    return (f'<circle cx="{num(ex)}" cy="{num(ey)}" r="8" fill="#fff" '
            f'stroke="{NAVY}" stroke-width="{3.5 * sm:g}"/>'
            f'<circle cx="{num(ex + 1)}" cy="{num(ey)}" r="3.8" fill="{NAVY}"/>')

def crab(shellfn, fill, shell, wink, cx, cy, sm=1.0, claw=1.15, small=0.78):
    R = 62
    ax, ay = cx + 0.42 * R, cy + 0.70 * R
    p = []
    # legs poke down from the opening; the shell then hides their tops
    for rx, ry, kx, ky, fx, fy in [(ax - 10, ay + 2, ax - 14, ay + 18, ax - 22, ay + 26),
                                   (ax - 2, ay + 4, ax - 4, ay + 22, ax - 6, ay + 32),
                                   (ax + 8, ay + 4, ax + 8, ay + 22, ax + 10, ay + 30)]:
        p.append(path(f"M {num(rx)} {num(ry)} L {num(kx)} {num(ky)} L {num(fx)} {num(fy)}",
                      w=6 * sm, extra=CAPROUND))
    p += shellfn(cx, cy - 2, R, shell, sm) if sm != 1.0 else shellfn(cx, cy - 2, R, shell)
    p.append(ellipse(ax + 2, ay + 2, 14, 12, fill=fill, w=3.5 * sm))   # body at the opening
    p.append(pincer(ax + 27, ay - 2, claw, -14, fill, sm))             # big claw, right
    if small:
        p.append(pincer(ax - 22, ay - 2, small, 176, fill, sm))        # small claw, left
    for i, (ex, ey) in enumerate([(ax - 26, ay - 42), (ax - 4, ay - 48)]):
        rx, ry = ax - 4, ay - 8
        p.append(path(f"M {num(rx)} {num(ry)} Q {num((rx + ex) / 2)} {num((ry + ey) / 2 - 4)} {num(ex)} {num(ey)}",
                      w=5 * sm, extra=CAP))
        p.append(eye(ex, ey - 2, wink and i == 1, sm))
    return "\n".join(p)

# fill, shell, background, wink
CRABS = [("#f6c9a6", "#e0a06b", "#f7dcc4", False),
         ("#f4b183", "#d98a55", "#f8dcc6", False),
         ("#f0995e", "#c46e38", "#f7d3b6", True),
         ("#ef8f6b", "#c96a4d", "#f6d0c2", False),
         ("#e8cf9a", "#c2a865", "#f2e6c8", False),
         ("#a9d6c6", "#69a68f", "#d9ece5", True),
         ("#7cc6c0", "#4a928b", "#cbe8e4", False),
         ("#6fb2c9", "#427f96", "#cbe3ec", False),
         ("#7fa8d6", "#4a76a0", "#d2e0f2", True)]

parts = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{W * 3}" height="{W * 3}" viewBox="0 0 {W * 3} {W * 3}">',
         f'<rect width="{W * 3}" height="{W * 3}" fill="#20303f"/>']
for i, (fill, shell, bg, wink) in enumerate(CRABS):
    r, c = divmod(i, 3)
    x, y = c * W, r * W
    parts.append(f'<rect x="{x + 4}" y="{y + 4}" width="{W - 8}" height="{W - 8}" fill="{bg}"/>')
    parts.append(crab(SHELLS[i], fill, shell, wink, x + W / 2 - 6, y + W / 2 - 4))
parts.append('</svg>')
svg = "\n".join(parts)
OUT.mkdir(parents=True, exist_ok=True)
(OUT / "brady-crabs.svg").write_text(svg)
page = '''<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>HighWire crabs</title>
<style>body{margin:0;background:#f4f1ea;display:flex;align-items:center;justify-content:center;min-height:100vh}
svg{width:min(92vw,92vh);height:auto;display:block;box-shadow:0 8px 40px rgba(20,30,50,.18)}</style></head><body>
''' + svg + '''
</body></html>'''
for name in ('brady.html', 'preview.html'):
    (OUT / name).write_text(page)

# ---- app icon: one crab, drawn large and simple for small sizes ----
# the cell crab has thin lines and two spirals, which turn to mush at 32 px,
# so this crab uses bold shapes: one big claw, short legs, one shell spiral
def icon_crab():
    fill, shellcol = "#f2a97c", CRABS[0][1]   # the brighter body keeps the claw
                                          # apart from the cream plate
    body = crab(shell_icon, fill, shellcol, False, 104, 104, sm=1.75, claw=1.65, small=0)
    return f'<g transform="translate(512,512) scale(5.2) translate(-110,-105)">{body}</g>'

icon = (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
        f'<rect x="16" y="16" width="992" height="992" rx="224" fill="{CRABS[0][2]}"/>'
        + icon_crab() + '</svg>')
(OUT / "app-icon.svg").write_text(icon)
print("ok", len(svg), len(icon))


def build_icons(src, dest):
    """Render app-icon.svg into the PNG and .icns files Tauri bundles."""
    if not all(shutil.which(t) for t in ("qlmanage", "magick", "iconutil")):
        print("skipped icons: qlmanage, magick and iconutil are needed")
        return
    with tempfile.TemporaryDirectory() as tmp:
        big = Path(tmp) / "big.png"
        subprocess.run(["qlmanage", "-t", "-s", "1024", "-o", tmp, str(src)],
                       check=True, capture_output=True)
        (Path(tmp) / f"{src.name}.png").rename(big)
        for size in (32, 64, 128, 256, 512):
            subprocess.run(["magick", str(big), "-resize", f"{size}x{size}",
                            str(dest / ("icon.png" if size == 512 else f"{size}x{size}.png"))],
                           check=True)
        (dest / "128x128@2x.png").write_bytes((dest / "256x256.png").read_bytes())
        (dest / "256x256.png").unlink()
        set_ = Path(tmp) / "icon.iconset"
        set_.mkdir()
        for name, size in [("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32),
                           ("icon_32x32@2x", 64), ("icon_128x128", 128), ("icon_128x128@2x", 256),
                           ("icon_256x256", 256), ("icon_256x256@2x", 512), ("icon_512x512", 512),
                           ("icon_512x512@2x", 1024)]:
            subprocess.run(["magick", str(big), "-resize", f"{size}x{size}",
                            str(set_ / f"{name}.png")], check=True)
        subprocess.run(["iconutil", "-c", "icns", str(set_), "-o", str(dest / "icon.icns")],
                       check=True)
        subprocess.run(["magick", str(dest / "icon.png"),
                        "-define", "icon:auto-resize=256,128,64,48,32,16", str(dest / "icon.ico")],
                       check=True)
        # the web pages use the same mark
        web = ROOT / "priv" / "static"
        for path, size in [(web / "favicon.ico", 32), (web / "images" / "favicon-32.png", 32),
                           (web / "images" / "apple-touch-icon.png", 180),
                           (web / "images" / "highwire-mark.png", 512)]:
            subprocess.run(["magick", str(big), "-resize", f"{size}x{size}", str(path)], check=True)
    print("icons written to", dest)


build_icons(OUT / "app-icon.svg", ROOT / "src-tauri" / "icons")
