#!/usr/bin/env python3
"""Generate the app icon and Top Shelf artwork (M11f).

One mark, drawn from shapes only — no stock imagery, no
source branding: a glass TV screen with a blue play
button, over the faint rows of a programme guide. The
colours are the app's own register: system blue (the
accent every screen already uses — AccentColor is the
system default) on deep navy, white for the play
triangle. The TV icon is three parallax layers (guide
rows / screen / play button), so tvOS focus moves the
button over the guide; the back layer is opaque, the
front two carry alpha, corners are square because the
system masks them.

Sizes (Apple HIG / Xcode brand-assets template):
  TV home icon   400x240 @1x, 800x480 @2x, layered
  TV store icon  1280x768, layered
  Top Shelf      1920x720 @1x, 3840x1440 @2x
  Top Shelf wide 2320x720 @1x, 4640x1440 @2x
  iOS icon       1024x1024 (single-size catalog)

Run: python3 tools/generate-app-assets.py
Writes the PNGs and Contents.json files in place and
names the brand assets in the TV target's build
settings (idempotent). Needs Pillow
(python3 -m pip install pillow) and a bold sans for
the Top Shelf wordmark (Noto Sans if present, else
DejaVu / a system supplemental font).

Why a generator in the repo instead of the PNGs: the
GitHub connector Atlas pushes through is UTF-8 text
only — it refused the PNGs outright — and committing
Contents.json files that reference missing images
would be a red build. One local run produces the
whole set, byte-stable shapes included; commit the
PNGs from the checkout that ran it.
"""
import json
import os
from PIL import Image, ImageDraw, ImageFont, ImageFilter

ROOT = os.path.join(os.path.dirname(__file__), "..")
NAVY_A = (7, 12, 26)       # deep navy, top-left
NAVY_B = (18, 38, 78)      # lifted navy, bottom-right
BLUE = (10, 132, 255)      # system blue (dark appearance)
BLUE_LIGHT = (100, 210, 255)
WHITE = (255, 255, 255)


def gradient(w, h):
    small = Image.new("RGB", (64, 64))
    px = small.load()
    for y in range(64):
        for x in range(64):
            t = (x + y) / 126.0
            px[x, y] = tuple(int(NAVY_A[i] + (NAVY_B[i] - NAVY_A[i]) * t)
                             for i in range(3))
    return small.resize((w, h), Image.BICUBIC)


def guide_rows(img, scale=1.0, alpha=1.0):
    """Faint programme-guide rows: segmented bars with
    gaps, one row carrying the blue 'on now' segment."""
    w, h = img.size
    overlay = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(overlay)
    rows = 7
    row_h = h * 0.055 * scale
    gap_y = h / (rows + 0.5)
    # Deterministic segment layouts, as fractions of width.
    layouts = [
        [(.04, .22), (.28, .18), (.48, .26), (.76, .20)],
        [(.04, .14), (.20, .30), (.52, .16), (.70, .26)],
        [(.04, .26), (.32, .20), (.54, .14), (.70, .12), (.84, .12)],
        [(.04, .18), (.24, .14), (.40, .30), (.72, .24)],
        [(.04, .12), (.18, .24), (.44, .20), (.66, .14), (.82, .14)],
        [(.04, .24), (.30, .16), (.48, .22), (.72, .24)],
        [(.04, .16), (.22, .26), (.50, .18), (.70, .26)],
    ]
    for i in range(rows):
        y = gap_y * (i + 0.55)
        for j, (x0, length) in enumerate(layouts[i % len(layouts)]):
            a = int((34 if (i + j) % 3 else 22) * alpha)
            d.rounded_rectangle(
                [w * x0, y, w * (x0 + length), y + row_h],
                radius=row_h / 2.4, fill=(170, 200, 255, a))
    # The on-now segment.
    y = gap_y * (3 + 0.55)
    d.rounded_rectangle([w * .40, y, w * .70, y + row_h],
                        radius=row_h / 2.4,
                        fill=BLUE + (int(90 * alpha),))
    img.alpha_composite(overlay)
    return img


def screen_layer(w, h, box):
    """The glass screen: dark panel, light rim, a soft
    top highlight, and a stand hint below."""
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    d = ImageDraw.Draw(img)
    x0, y0, x1, y1 = box
    r = (y1 - y0) * 0.13
    # Soft shadow under the panel.
    shadow = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).rounded_rectangle(
        [x0, y0 + (y1 - y0) * .05, x1, y1 + (y1 - y0) * .05],
        radius=r, fill=(0, 0, 0, 150))
    img.alpha_composite(shadow.filter(
        ImageFilter.GaussianBlur((y1 - y0) * .045)))
    d = ImageDraw.Draw(img)
    d.rounded_rectangle(box, radius=r, fill=(9, 16, 34, 255),
                        outline=(150, 190, 255, 210),
                        width=max(2, int((y1 - y0) * .012)))
    # Top highlight inside the rim.
    inset = (y1 - y0) * .035
    d.rounded_rectangle(
        [x0 + inset, y0 + inset, x1 - inset, y0 + (y1 - y0) * .30],
        radius=r * .8, fill=(140, 185, 255, 13))
    # Stand.
    cx = (x0 + x1) / 2
    sw, sh = (x1 - x0) * .20, (y1 - y0) * .045
    d.rounded_rectangle([cx - sw / 2, y1 + sh * .9, cx + sw / 2, y1 + sh * 1.9],
                        radius=sh / 2, fill=(150, 190, 255, 190))
    return img


def play_layer(w, h, box):
    """The play button: blue disc, lighter rim light,
    white triangle."""
    img = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    x0, y0, x1, y1 = box
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    r = (y1 - y0) * 0.30
    shadow = Image.new("RGBA", (w, h), (0, 0, 0, 0))
    ImageDraw.Draw(shadow).ellipse(
        [cx - r, cy - r + r * .10, cx + r, cy + r + r * .10],
        fill=(0, 0, 0, 160))
    img.alpha_composite(shadow.filter(ImageFilter.GaussianBlur(r * .12)))
    d = ImageDraw.Draw(img)
    d.ellipse([cx - r, cy - r, cx + r, cy + r], fill=BLUE + (255,))
    d.ellipse([cx - r, cy - r, cx + r, cy + r],
              outline=BLUE_LIGHT + (220,), width=max(2, int(r * .045)))
    # Triangle, optically centred (shifted right of the
    # geometric centre, as every play button is).
    t = r * 0.46
    d.polygon([(cx - t * .62, cy - t), (cx - t * .62, cy + t),
               (cx + t * 1.05, cy)], fill=WHITE + (255,))
    return img


def render(w, h, layers=("back", "middle", "front"),
           screen=(.20, .17, .80, .78), rows_alpha=1.0):
    """Render at 2x and downscale, for antialiased edges
    (Pillow shapes have none of their own)."""
    ss = 2 if w <= 2600 else 1
    W, H = w * ss, h * ss
    box = (W * screen[0], H * screen[1], W * screen[2], H * screen[3])
    out = {}
    if "back" in layers:
        back = gradient(W, H).convert("RGBA")
        out["back"] = guide_rows(back, alpha=rows_alpha)
    if "middle" in layers:
        out["middle"] = screen_layer(W, H, box)
    if "front" in layers:
        out["front"] = play_layer(W, H, box)
    return {k: (v.resize((w, h), Image.LANCZOS) if ss > 1 else v)
            for k, v in out.items()}


def composite(parts):
    img = parts["back"].copy()
    img.alpha_composite(parts["middle"])
    img.alpha_composite(parts["front"])
    return img


def font(size, bold=True):
    names = (["NotoSans-Bold.ttf"] if bold else ["NotoSans-Medium.ttf"]) \
        + ["DejaVuSans-Bold.ttf", "DejaVuSans.ttf"]
    for base in ("/usr/share/fonts/truetype/noto/",
                 "/usr/share/fonts/truetype/dejavu/",
                 "/System/Library/Fonts/Supplemental/"):
        for name in names:
            path = base + name
            if os.path.exists(path):
                return ImageFont.truetype(path, size)
    return ImageFont.load_default(size=size)


def top_shelf(w, h):
    ss = 2 if w <= 2600 else 1
    W, H = w * ss, h * ss
    img = guide_rows(gradient(W, H).convert("RGBA"), alpha=0.85)
    # Mark centred in the upper two-thirds; the wide
    # image's safe zone is the centre, so nothing that
    # matters sits near an edge.
    sw, sh = H * 0.86, H * 0.50
    box = ((W - sw) / 2, H * .10, (W + sw) / 2, H * .10 + sh)
    img.alpha_composite(screen_layer(W, H, box))
    img.alpha_composite(play_layer(W, H, box))
    d = ImageDraw.Draw(img)
    title = font(int(H * .135))
    sub = font(int(H * .052), bold=False)
    d.text((W / 2, H * .745), "IPTV", font=title, fill=WHITE,
           anchor="mm")
    d.text((W / 2, H * .875), "Live TV  ·  On Demand", font=sub,
           fill=(170, 200, 240), anchor="mm")
    return img.resize((w, h), Image.LANCZOS) if ss > 1 else img


def save(img, path, opaque=False):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    (img.convert("RGB") if opaque else img).save(path, optimize=True)
    print(os.path.relpath(path, ROOT), img.size)


def contents(path, payload):
    payload = dict(payload)
    payload["info"] = {"author": "xcode", "version": 1}
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(payload, f, indent=2)
        f.write("\n")


def imageset(folder, entries):
    """entries: [(scale, filename)]"""
    contents(os.path.join(folder, "Contents.json"), {"images": [
        {"filename": name, "idiom": "tv", "scale": scale}
        for scale, name in entries]})


def imagestack(folder, sizes):
    """sizes: [(scale, (w, h))] — three layers, Front
    first in Contents.json, as Xcode's template writes
    them (top of the stack first)."""
    contents(os.path.join(folder, "Contents.json"), {"layers": [
        {"filename": f"{n}.imagestacklayer"}
        for n in ("Front", "Middle", "Back")]})
    rendered = {scale: render(w, h) for scale, (w, h) in sizes}
    for layer in ("Front", "Middle", "Back"):
        layer_dir = os.path.join(folder, f"{layer}.imagestacklayer")
        contents(os.path.join(layer_dir, "Contents.json"), {})
        entries = []
        for scale, (w, h) in sizes:
            name = f"{layer.lower()}@{scale}.png"
            save(rendered[scale][layer.lower()],
                 os.path.join(layer_dir, "Content.imageset", name),
                 opaque=(layer == "Back"))
            entries.append((scale, name))
        imageset(os.path.join(layer_dir, "Content.imageset"), entries)


def main():
    # iOS: one 1024 master in the existing catalog. The
    # screen sits larger in the square; no alpha (the
    # store refuses it), square corners (the system masks).
    ios = os.path.join(ROOT, "iptv-ios/Assets.xcassets/AppIcon.appiconset")
    save(composite(render(1024, 1024, screen=(.13, .24, .87, .72))),
         os.path.join(ios, "AppIcon1024.png"), opaque=True)
    contents(os.path.join(ios, "Contents.json"), {"images": [
        {"filename": "AppIcon1024.png", "idiom": "universal",
         "platform": "ios", "size": "1024x1024"}]})

    # tvOS: its OWN catalog in iptv-tv/ — the TV target
    # also includes the iptv-ios group, so the shared
    # catalog would hand the iPhone a brand-assets set
    # and the TV two catalogs with one name. Asset names
    # are unique across both, which is what actool needs.
    tv = os.path.join(ROOT, "iptv-tv/TVAssets.xcassets")
    contents(os.path.join(tv, "Contents.json"), {})
    brand = os.path.join(tv, "App Icon & Top Shelf Image.brandassets")
    contents(os.path.join(brand, "Contents.json"), {"assets": [
        {"filename": "App Icon - Large.imagestack", "idiom": "tv",
         "role": "primary-app-icon", "size": "1280x768"},
        {"filename": "App Icon - Small.imagestack", "idiom": "tv",
         "role": "primary-app-icon", "size": "400x240"},
        {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv",
         "role": "top-shelf-image-wide", "size": "2320x720"},
        {"filename": "Top Shelf Image.imageset", "idiom": "tv",
         "role": "top-shelf-image", "size": "1920x720"},
    ]})
    imagestack(os.path.join(brand, "App Icon - Small.imagestack"),
               [("1x", (400, 240)), ("2x", (800, 480))])
    imagestack(os.path.join(brand, "App Icon - Large.imagestack"),
               [("1x", (1280, 768))])
    for folder, sizes in (("Top Shelf Image.imageset",
                           [("1x", (1920, 720)), ("2x", (3840, 1440))]),
                          ("Top Shelf Image Wide.imageset",
                           [("1x", (2320, 720)), ("2x", (4640, 1440))])):
        entries = []
        for scale, (w, h) in sizes:
            name = f"top-shelf@{scale}.png"
            save(top_shelf(w, h), os.path.join(brand, folder, name),
                 opaque=True)
            entries.append((scale, name))
        imageset(os.path.join(brand, folder), entries)


def patch_pbxproj():
    """Name the brand assets in the TV target's Debug
    and Release settings, if not already named. The
    TV configs are the ones carrying the TV
    entitlements."""
    path = os.path.join(ROOT, "iptv-ios.xcodeproj/project.pbxproj")
    with open(path) as f:
        s = f.read()
    if "App Icon & Top Shelf Image" in s:
        print("project.pbxproj already names the brand assets")
        return
    accent = "ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME = AccentColor;"
    parts = s.split(accent)
    out = parts[0]
    for part in parts[1:]:
        if "iptv-tv.entitlements" in part[:500]:
            out += ('ASSETCATALOG_COMPILER_APPICON_NAME = '
                    '"App Icon & Top Shelf Image";\n\t\t\t\t' + accent + part)
        else:
            out += accent + part
    with open(path, "w") as f:
        f.write(out)
    print("project.pbxproj: TV target names the brand assets")


if __name__ == "__main__":
    main()
    patch_pbxproj()
