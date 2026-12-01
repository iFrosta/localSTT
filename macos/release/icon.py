"""Generate a Finder icon from the largest embedded PNG in the stock multi-size ICO."""
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

source, output = map(Path, sys.argv[1:])
data = source.read_bytes()
reserved, kind, count = struct.unpack_from("<HHH", data)
if (reserved, kind) != (0, 1):
    raise ValueError("Expected Windows icon resource")

images = {}
for i in range(count):
    width, height, _, _, _, _, size, offset = struct.unpack_from("<BBBBHHII", data, 6 + 16 * i)
    image = data[offset:offset + size]
    if width == height and image.startswith(b"\x89PNG\r\n\x1a\n"):
        images[width or 256] = image

with tempfile.TemporaryDirectory() as work:
    iconset = Path(work) / "LocalSTT.iconset"
    iconset.mkdir()
    original = Path(work) / "original.png"
    original.write_bytes(images[max(images)])
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            pixels = size * scale
            suffix = "@2x" if scale == 2 else ""
            dest = iconset / f"icon_{size}x{size}{suffix}.png"
            if pixels in images:
                dest.write_bytes(images[pixels])
            else:
                subprocess.run(["sips", "-z", str(pixels), str(pixels), str(original),
                                "--out", str(dest)], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["iconutil", "-c", "icns", "-o", str(output), str(iconset)], check=True)
