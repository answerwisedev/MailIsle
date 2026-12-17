"""Regenerate the MailIsle icons on macOS with sips and Pillow."""

import json
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET

from PIL import Image, ImageDraw


APP = Path(__file__).resolve().parents[1] / "MailisleClient"
SOURCE = APP / "assets/brand/mailisle.svg"
SVG_NS = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG_NS)


def render_icon(temp, inset=0, radius=0):
    art = ET.parse(SOURCE)
    background = art.find(f"{{{SVG_NS}}}rect[@id='background']")
    symbol = art.find(f"{{{SVG_NS}}}g[@id='symbol']")
    background.set("rx", str(radius))
    if inset:
        size = 128 - 2 * inset
        transform = f"translate({inset} {inset}) scale({size / 128})"
        background.set("transform", transform)
        symbol.set("transform", transform)

    svg = temp / "icon.svg"
    png = temp / "icon.png"
    art.write(svg, encoding="utf-8")
    subprocess.run(
        ["sips", "-s", "format", "png", str(svg), "--out", str(png)],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    with Image.open(png) as image:
        return image.convert("RGBA")


def write_png(image, path, pixels):
    image.resize((pixels, pixels), Image.Resampling.LANCZOS).save(path, optimize=True)


def write_catalog(image, platform):
    catalog = APP / platform / "Runner/Assets.xcassets/AppIcon.appiconset"
    slots = json.loads((catalog / "Contents.json").read_text())["images"]
    for slot in slots:
        points = float(slot["size"].split("x")[0])
        scale = int(slot["scale"].removesuffix("x"))
        write_png(image, catalog / slot["filename"], int(points * scale))


def make_circle(image):
    size = image.size[0]
    mask = Image.new("L", (size, size), 0)
    ImageDraw.Draw(mask).ellipse((0, 0, size - 1, size - 1), fill=255)
    out = Image.new("RGBA", (size, size), (0, 0, 0, 0))
    out.paste(image.convert("RGBA"), (0, 0), mask)
    return out


def main():
    with tempfile.TemporaryDirectory() as directory:
        temp = Path(directory)
        # iOS, legacy Android, and maskable web icons let the OS shape the full-bleed tile.
        full = render_icon(temp).convert("RGB")
        rounded = render_icon(temp, radius=30)
        desktop = render_icon(temp, inset=11, radius=29)
        android_round = make_circle(full)

    write_catalog(full, "ios")
    write_catalog(desktop, "macos")
    write_png(rounded, APP / "assets/brand/mark.png", 256)

    resources = APP / "android/app/src/main/res"
    for density, pixels in (
        ("mdpi", 48),
        ("hdpi", 72),
        ("xhdpi", 96),
        ("xxhdpi", 144),
        ("xxxhdpi", 192),
    ):
        write_png(full, resources / f"mipmap-{density}/ic_launcher.png", pixels)
        write_png(android_round, resources / f"mipmap-{density}/ic_launcher_round.png", pixels)

    web = APP / "web"
    write_png(rounded, web / "favicon.png", 32)
    for pixels in (192, 512):
        write_png(rounded, web / f"icons/Icon-{pixels}.png", pixels)
        write_png(full, web / f"icons/Icon-maskable-{pixels}.png", pixels)

    rounded.save(
        APP / "windows/runner/resources/app_icon.ico",
        sizes=[(pixels, pixels) for pixels in (16, 24, 32, 48, 64, 128, 256)],
    )


if __name__ == "__main__":
    main()
