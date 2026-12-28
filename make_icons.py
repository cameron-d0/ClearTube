#!/usr/bin/env python3
"""Writes ClearTube/Assets.xcassets with the tvOS app icon (2 parallax layers)
and Top Shelf images. Standard library only. Run from the project folder:
  python3 make_icons.py
"""
import json, os, struct, zlib

ROOT = "ClearTube/Assets.xcassets"
INFO = {"info": {"author": "xcode", "version": 1}}

def png(path, w, h, pixel):
    rows = bytearray()
    for y in range(h):
        rows.append(0)
        for x in range(w):
            rows += bytes(pixel(x / w, y / h))
    def chunk(t, d): return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    data = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)) \
        + chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b"")
    with open(path, "wb") as f: f.write(data)

def back(u, v):            # deep teal-blue gradient (deliberately not YouTube red)
    return (10, 90 - int(30 * v), 140 - int(50 * v), 255)

def front(u, v):           # white ring with a play triangle inside
    aspect = 5 / 3         # icons are 5:3
    x, y = (u - 0.5) * aspect, v - 0.5
    r = (x * x + y * y) ** 0.5
    ring = 0.30 <= r <= 0.36
    tri = -0.10 <= x <= 0.16 and abs(y) <= (0.16 - x) * 0.6
    return (255, 255, 255, 255) if ring or tri else (0, 0, 0, 0)

def shelf(u, v):           # Top Shelf: teal band, ring + triangle at left third
    x, y = (u - 0.2) * 2.67, v - 0.5
    r = (x * x + y * y) ** 0.5
    ring = 0.28 <= r <= 0.33
    tri = -0.09 <= x <= 0.14 and abs(y) <= (0.14 - x) * 0.6
    return (255, 255, 255, 255) if ring or tri else (10, 85 - int(25 * v), 130 - int(45 * v), 255)

def write(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f: json.dump(obj, f, indent=2)

def imageset(dirpath, name, sizes, pixel):
    images = []
    for scale, (w, h) in sizes.items():
        fn = f"{name}{'' if scale == '1x' else '@' + scale}.png"
        os.makedirs(dirpath, exist_ok=True)
        png(os.path.join(dirpath, fn), w, h, pixel)
        images.append({"filename": fn, "idiom": "tv", "scale": scale})
    write(os.path.join(dirpath, "Contents.json"), {"images": images, **INFO})

write(f"{ROOT}/Contents.json", INFO)
brand = f"{ROOT}/App Icon & Top Shelf Image.brandassets"
write(f"{brand}/Contents.json", {"assets": [
    {"filename": "App Icon.imagestack", "idiom": "tv", "role": "primary-app-icon", "size": "400x240"},
    {"filename": "Top Shelf Image.imageset", "idiom": "tv", "role": "top-shelf-image", "size": "1920x720"},
    {"filename": "Top Shelf Image Wide.imageset", "idiom": "tv", "role": "top-shelf-image-wide", "size": "2320x720"},
], **INFO})
stack = f"{brand}/App Icon.imagestack"
write(f"{stack}/Contents.json", {"layers": [{"filename": "Front.imagestacklayer"}, {"filename": "Back.imagestacklayer"}], **INFO})
for layer, pixel in (("Front", front), ("Back", back)):
    write(f"{stack}/{layer}.imagestacklayer/Contents.json", INFO)
    imageset(f"{stack}/{layer}.imagestacklayer/Content.imageset", layer.lower(), {"1x": (400, 240), "2x": (800, 480)}, pixel)
imageset(f"{brand}/Top Shelf Image.imageset", "shelf", {"1x": (1920, 720), "2x": (3840, 1440)}, shelf)
imageset(f"{brand}/Top Shelf Image Wide.imageset", "shelfwide", {"1x": (2320, 720), "2x": (4640, 1440)}, shelf)
print("wrote", ROOT)
