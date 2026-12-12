"""Render Lucide List Music on the Tag Fixer macOS icon background."""
from pathlib import Path
from PIL import Image, ImageDraw

assets = Path(__file__).resolve().parent / "assets"
iconset = assets / "TagFixer.iconset"
iconset.mkdir(exist_ok=True)
image = Image.new("RGBA", (2048, 2048))
draw = ImageDraw.Draw(image)
draw.rounded_rectangle((80, 80, 1968, 1968), radius=420, fill="#181d20")
draw.rounded_rectangle((112, 112, 1936, 1936), radius=388, outline="#333d42", width=8)
# Lucide's original 24 × 24 geometry, translated into the icon canvas.
scale, offset = 64, 256
def point(x, y):
    return (offset + x * scale, offset + y * scale)
def line(a, b):
    start, end = point(*a), point(*b)
    width = 2 * scale
    draw.line((start, end), fill="#cafa78", width=width)
    for x, y in (start, end):
        draw.ellipse((x-width/2, y-width/2, x+width/2, y+width/2), fill="#cafa78")
line((16, 5), (3, 5))
line((11, 12), (3, 12))
line((11, 19), (3, 19))
line((21, 16), (21, 5))
x, y = point(18, 16)
radius = 3 * scale
draw.ellipse((x-radius-scale, y-radius-scale, x+radius+scale, y+radius+scale), fill="#cafa78")
draw.ellipse((x-radius+scale, y-radius+scale, x+radius-scale, y+radius-scale), fill="#181d20")
for size in (16, 32, 128, 256, 512):
    for factor, suffix in ((1, ""), (2, "@2x")):
        pixels = size * factor
        image.resize((pixels, pixels), Image.Resampling.LANCZOS).save(
            iconset / f"icon_{size}x{size}{suffix}.png"
        )
image.resize((1024, 1024), Image.Resampling.LANCZOS).save(assets / "TagFixer.png")

image.resize((1024, 1024), Image.Resampling.LANCZOS).save(
    assets / "TagFixer.icns", format="ICNS"
)
