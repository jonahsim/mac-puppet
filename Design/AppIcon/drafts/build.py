#!/usr/bin/env python3
"""Draft app icons: flat SVG layers assembled into Icon Composer documents.

Usage: build.py [output-folder]   (default: drafts/out)

Each draft becomes <name>.icon plus a sheet showing every iOS appearance, and
overview.png compares them all. Nothing here touches MacPuppet/.

Clear and Tinted are derived by iOS from brightness, so every draft keeps a light
body, a dark screen and a light face: the face still reads once colour is gone.
"""
import json, math, subprocess, sys
from pathlib import Path
from PIL import Image, ImageDraw, ImageFont

here = Path(__file__).resolve().parent
out = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else here / "out"
TOOL = "/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool"

# ---------- geometry ----------

def xform(cx, cy, s, a):
    """Local -> canvas point mapper, and the matching SVG transform."""
    r = math.radians(a)
    def f(x, y):
        return (cx + s * (x * math.cos(r) - y * math.sin(r)), cy + s * (x * math.sin(r) + y * math.cos(r)))
    return f, f'translate({cx} {cy}) rotate({a}) scale({s})'

def svg(body):
    return f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">{body}</svg>\n'

def fuzz(points, r, fill):
    return "".join(f'<circle cx="{x:.1f}" cy="{y:.1f}" r="{r}" fill="{fill}"/>' for x, y in points)

def ellipse_edge(cx, cy, rx, ry, step, wobble=0.0):
    n = max(8, int(2 * math.pi * math.sqrt((rx * rx + ry * ry) / 2) / step))
    pts = []
    for i in range(n):
        t = 2 * math.pi * i / n
        k = 1 + wobble * (0.5 - ((i * 7919) % 13) / 13)   # fixed jitter so tufts aren't uniform
        pts.append((cx + rx * k * math.cos(t), cy + ry * k * math.sin(t)))
    return pts

def capsule_edge(x1, y1, x2, y2, w, step):
    d = math.hypot(x2 - x1, y2 - y1)
    ux, uy = (x2 - x1) / d, (y2 - y1) / d
    nx, ny = -uy * w, ux * w
    pts = []
    for i in range(int(d / step) + 1):
        t = i * step
        for sgn in (1, -1):
            pts.append((x1 + ux * t + sgn * nx, y1 + uy * t + sgn * ny))
    for cx, cy, base in ((x1, y1, math.atan2(-uy, -ux)), (x2, y2, math.atan2(uy, ux))):
        n = max(3, int(math.pi * w / step))
        for i in range(n + 1):
            t = base - math.pi / 2 + math.pi * i / n
            pts.append((cx + w * math.cos(t), cy + w * math.sin(t)))
    return pts

def capsule(x1, y1, x2, y2, w, fill):
    return f'<line x1="{x1}" y1="{y1}" x2="{x2}" y2="{y2}" stroke="{fill}" stroke-width="{2 * w}" stroke-linecap="round"/>'

# ---------- the Mac (local units: 100 wide, centred) ----------
# body -50..50 x -62..62; screen -37..37 x -50..2

def mac_body(t, cream, shade):
    return (f'<g transform="{t}">'
            f'<rect x="-50" y="-62" width="100" height="124" rx="10" fill="{cream}"/>'
            f'<rect x="-44" y="56" width="88" height="10" rx="4" fill="{shade}"/>'
            f'<rect x="10" y="30" width="27" height="5" rx="2.5" fill="{shade}"/>'
            '</g>')

def mac_screen(t, dark, x=-37, y=-50, w=74, h=52):
    return f'<g transform="{t}"><rect x="{x}" y="{y}" width="{w}" height="{h}" rx="7" fill="{dark}"/></g>'

def face(t, glow, mouth="smile", oy=-24):
    eyes = (f'<ellipse cx="-13" cy="{oy - 7}" rx="4.2" ry="5.6" fill="{glow}"/>'
            f'<ellipse cx="13" cy="{oy - 7}" rx="4.2" ry="5.6" fill="{glow}"/>')
    if mouth == "smile":
        m = f'<path d="M -12 {oy + 6} Q 0 {oy + 17} 12 {oy + 6}" fill="none" stroke="{glow}" stroke-width="4.4" stroke-linecap="round"/>'
    else:   # muppet: wide open D
        m = f'<path d="M -17 {oy + 4} L 17 {oy + 4} Q 15 {oy + 22} 0 {oy + 22} Q -15 {oy + 22} -17 {oy + 4} Z" fill="{glow}" stroke="{glow}" stroke-width="2" stroke-linejoin="round"/>'
    return f'<g transform="{t}">{eyes}{m}</g>'

# ---------- drafts ----------
# Each returns (fill, dark fill, groups); a group is a list of (layer name, svg), top first.

def strings_layer(anchors, ends, colour, width=11):
    return svg("".join(f'<line x1="{a[0]:.1f}" y1="{a[1]:.1f}" x2="{b[0]:.1f}" y2="{b[1]:.1f}" stroke="{colour}" '
                       f'stroke-width="{width}" stroke-linecap="round"/>' for a, b in zip(anchors, ends)))

def marionette():
    """Classic Mac dangling from a wooden control bar."""
    p, t = xform(512, 650, 4.3, -7)
    ends = [p(-41, -62), p(0, -62), p(41, -62)]
    anchors = [(288, 160), (512, 290), (736, 160)]
    bar = svg(capsule(288, 160, 736, 160, 28, "#f4c98d") + capsule(512, 84, 512, 290, 28, "#e9b574"))
    return ("#7cc8ff", "#3a7fe8"), "#0e1a33", [
        [("face", svg(face(t, "#dff4ff"))), ("screen", svg(mac_screen(t, "#1d2a44"))),
         ("mac", svg(mac_body(t, "#f6ecd9", "#d8c7a7")))],
        [("strings", strings_layer(anchors, ends, "#ffffff")), ("bar", bar)],
    ]

def phone_controls():
    """The iPhone itself is the control bar; the Mac hangs from it."""
    p, t = xform(512, 672, 3.9, 6)
    ends = [p(-41, -62), p(0, -62), p(41, -62)]
    anchors = [(330, 262), (512, 262), (694, 262)]
    phone = svg('<rect x="268" y="72" width="488" height="214" rx="70" fill="#f7f7f9"/>')
    glass = svg('<rect x="290" y="94" width="444" height="170" rx="50" fill="#262a33"/><rect x="306" y="146" width="22" height="66" rx="11" fill="#0b0c10"/>'
                '<path d="M 494 140 L 494 210 L 511 194 L 524 222 L 538 216 L 525 189 L 548 188 Z" fill="#f7f7f9" '
                'stroke="#f7f7f9" stroke-width="6" stroke-linejoin="round"/>')
    return ("#ffb36b", "#ff5f6d"), "#2a1220", [
        [("face", svg(face(t, "#fff1e6"))), ("screen", svg(mac_screen(t, "#2b1d2a"))),
         ("mac", svg(mac_body(t, "#fbf3e6", "#e3cfb4")))],
        [("phone-glass", glass), ("phone", phone), ("strings", strings_layer(anchors, ends, "#ffffff"))],
    ]

def fluffy_body():
    """A fur-covered puppet body with a Mac for a head, arms up."""
    p, t = xform(512, 430, 4.1, 4)
    fur, r = "#3d8bff", 30
    parts = [  # (kind, args)
        ("ell", (512, 1050, 330, 230)), ("ell", (512, 760, 110, 100)),
        ("cap", (300, 900, 196, 600, 50)), ("cap", (724, 900, 828, 600, 50)),
        ("ell", (186, 540, 70, 74)), ("ell", (838, 540, 70, 74)),
    ]
    shapes, edge = "", []
    for kind, a in parts:
        if kind == "ell":
            shapes += f'<ellipse cx="{a[0]}" cy="{a[1]}" rx="{a[2]}" ry="{a[3]}" fill="{fur}"/>'
            edge += ellipse_edge(*a, step=38)
        else:
            shapes += capsule(*a, fur)
            edge += capsule_edge(*a, step=38)
    return ("#ffe08a", "#ffab4a"), "#1d1530", [
        [("face", svg(face(t, "#e6fff4", "muppet"))), ("screen", svg(mac_screen(t, "#173040"))),
         ("mac", svg(mac_body(t, "#f6ecd9", "#d8c7a7")))],
        [("fur", svg(shapes + fuzz(edge, r, fur)))],
    ]

def fluffy_head():
    """A fluffy puppet head whose face is a Mac screen."""
    fur, r = "#ff5fa2", 38
    shapes = '<ellipse cx="512" cy="590" rx="320" ry="310" fill="%s"/>' % fur
    edge = ellipse_edge(512, 590, 320, 310, step=48)
    for tuft in ((512, 300, 512, 150, 40), (430, 320, 370, 190, 34), (594, 320, 654, 190, 34)):
        shapes += capsule(*tuft, fur)
        edge += capsule_edge(*tuft, step=46)
    _, t = xform(512, 600, 4.6, 0)
    bezel = svg(f'<g transform="{t}"><rect x="-46" y="-40" width="92" height="76" rx="14" fill="#f6ecd9"/></g>')
    screen = svg(mac_screen(t, "#1e1b33", -38, -32, 76, 60))
    return ("#5b6cff", "#2a2f9e"), "#120f24", [
        [("face", svg(face(t, "#eef0ff", "muppet", oy=-4))), ("screen", screen), ("bezel", bezel)],
        [("fur", svg(shapes + fuzz(edge, r, fur)))],
    ]

DRAFTS = [
    ("A1-marionette", "Mac on strings", marionette),
    ("A2-phone-controls", "Phone as the control bar", phone_controls),
    ("B1-fluffy-body", "Fluffy puppet, Mac head", fluffy_body),
    ("B2-fluffy-head", "Fluffy head, Mac face", fluffy_head),
]

# ---------- Icon Composer ----------

def colour(hexs):
    h = hexs.lstrip("#")
    r, g, b = (int(h[i:i + 2], 16) / 255 for i in (0, 2, 4))
    return f"srgb:{r:.5f},{g:.5f},{b:.5f},1.00000"

def write_icon(name, draft):
    (top, bottom), dark, groups = draft()
    doc = out / f"{name}.icon"
    (doc / "Assets").mkdir(parents=True, exist_ok=True)
    groups_json = []
    for g in groups:
        layers = []
        for lname, content in g:
            (doc / "Assets" / f"{lname}.svg").write_text(content)
            layer = {"name": lname, "image-name": f"{lname}.svg"}
            if lname == "strings":
                layer["glass"] = False
            layers.append(layer)
        groups_json.append({"layers": layers, "shadow": {"kind": "neutral", "opacity": 0.5},
                            "translucency": {"enabled": True, "value": 0.4}})
    (doc / "icon.json").write_text(json.dumps({
        "fill": {"linear-gradient": [colour(top), colour(bottom)]},
        "fill-specializations": [{"appearance": "dark", "value": {"solid": colour(dark)}}],
        "groups": groups_json,
        "supported-platforms": {"squares": ["iOS"]},
    }, indent=2) + "\n")
    return doc

STYLES = ["Default", "Dark", "ClearLight", "ClearDark", "TintedLight", "TintedDark"]

def render(doc, style, size=1024):
    png = out / "renders" / f"{doc.stem}-{style}.png"
    png.parent.mkdir(parents=True, exist_ok=True)
    cmd = [TOOL, str(doc), "--export-image", "--output-file", str(png), "--platform", "iOS",
           "--rendition", style, "--width", str(size), "--height", str(size), "--scale", "1"]
    if style.startswith("Tinted"):
        cmd += ["--tint-color", "0.6", "--tint-strength", "0.6"]
    run = subprocess.run(cmd, capture_output=True, text=True)
    if not png.exists():
        sys.exit(f"{doc.stem} {style}: {run.stdout}{run.stderr}")
    return Image.open(png).convert("RGBA")

def backdrop(style, w, h):
    """Approximate wallpaper behind the icon: a photo-ish gradient for light styles."""
    img = Image.new("RGB", (w, h))
    d = ImageDraw.Draw(img)
    light = style in ("Default", "ClearLight", "TintedLight")
    a, b = ((120, 150, 190), (196, 160, 150)) if light else ((22, 24, 34), (44, 36, 54))
    for x in range(w):
        f = x / max(1, w - 1)
        d.line([(x, 0), (x, h)], fill=tuple(int(a[i] + (b[i] - a[i]) * f) for i in range(3)))
    return img

FONT = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 26)

def overview(renders):
    cell, small, pad, label_w = 200, 64, 28, 300
    w = label_w + len(STYLES) * (cell + pad) + pad
    h = 70 + len(DRAFTS) * (cell + small + 3 * pad)
    sheet = Image.new("RGB", (w, h), (30, 32, 38))
    d = ImageDraw.Draw(sheet)
    for c, style in enumerate(STYLES):
        x = label_w + pad + c * (cell + pad)
        col = backdrop(style, cell + pad, h - 60)
        sheet.paste(col, (x - pad // 2, 60))
        d.text((x, 18), style, fill=(235, 235, 240), font=FONT)
    for r, (name, title, _) in enumerate(DRAFTS):
        y = 70 + r * (cell + small + 3 * pad) + pad
        d.text((20, y + cell // 2 - 30), name, fill=(255, 255, 255), font=FONT)
        d.text((20, y + cell // 2 + 4), title, fill=(160, 165, 175), font=FONT)
        for c, style in enumerate(STYLES):
            x = label_w + pad + c * (cell + pad)
            icon = renders[name][style]
            big = icon.resize((cell, cell), Image.LANCZOS)
            sheet.paste(big, (x, y), big)
            tiny = icon.resize((small, small), Image.LANCZOS)
            sheet.paste(tiny, (x + (cell - small) // 2, y + cell + pad // 2), tiny)
    sheet.save(out / "overview.png")

def main():
    out.mkdir(parents=True, exist_ok=True)
    renders = {}
    for name, _, draft in DRAFTS:
        doc = write_icon(name, draft)
        renders[name] = {s: render(doc, s) for s in STYLES}
    overview(renders)
    print("wrote", out / "overview.png")

if __name__ == "__main__":
    main()
