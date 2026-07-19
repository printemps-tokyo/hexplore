#!/usr/bin/env python3
"""Generate the tiny sample files in testdata/ (no dependencies)."""

import math
import os
import struct
import zipfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.join(HERE, "..", "testdata")


def png_chunk(ctype: bytes, data: bytes) -> bytes:
    return (
        struct.pack(">I", len(data))
        + ctype
        + data
        + struct.pack(">I", zlib.crc32(ctype + data) & 0xFFFFFFFF)
    )


def make_png(path: str) -> None:
    width = height = 8
    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)  # 8-bit RGB
    rows = b""
    for y in range(height):
        rows += b"\x00"  # filter: none
        for x in range(width):
            rows += bytes((x * 32 % 256, y * 32 % 256, (x + y) * 16 % 256))
    body = (
        b"\x89PNG\r\n\x1a\n"
        + png_chunk(b"IHDR", ihdr)
        + png_chunk(b"gAMA", struct.pack(">I", 45455))
        + png_chunk(b"pHYs", struct.pack(">IIB", 2835, 2835, 1))  # 72 DPI
        + png_chunk(b"tEXt", b"Software\x00hexplore testdata generator")
        + png_chunk(b"IDAT", zlib.compress(rows, 9))
        + png_chunk(b"IEND", b"")
    )
    with open(path, "wb") as f:
        f.write(body)


def gif_subblocks(data: bytes) -> bytes:
    out = b""
    for i in range(0, len(data), 255):
        part = data[i : i + 255]
        out += bytes((len(part),)) + part
    return out + b"\x00"


def make_gif(path: str) -> None:
    # 4x4, global color table with 4 colors, one frame, NETSCAPE loop ext.
    lsd = struct.pack("<HHBBB", 4, 4, 0x91, 0, 0)  # GCT, 2-bit color res, 4 colors
    gct = bytes(
        (0, 0, 0, 255, 255, 255, 255, 0, 0, 0, 0, 255)
    )  # black, white, red, blue
    netscape = b"\x21\xff\x0bNETSCAPE2.0" + gif_subblocks(b"\x01\x00\x00")
    gce = b"\x21\xf9\x04\x04\x0a\x00\x00\x00"  # delay 100 ms
    img_desc = b"\x2c" + struct.pack("<HHHHB", 0, 0, 4, 4, 0)
    # Uncompressed-style LZW for a tiny frame: 2-bit codes.
    # Pixel indices: checkerboard of colors 0..3.
    pixels = [(x + y) % 4 for y in range(4) for x in range(4)]
    # Simplest valid encoding: emit clear code before each pixel code.
    # code size 2 -> clear=4, end=5, codes are 3 bits after clear.
    bits = []

    def put(code: int, width: int) -> None:
        for b in range(width):
            bits.append((code >> b) & 1)

    put(4, 3)  # initial clear
    for p in pixels:
        put(p, 3)
        put(4, 3)  # keep the table reset so widths never grow
    put(5, 3)  # end of information
    data = bytearray()
    for i in range(0, len(bits), 8):
        byte = 0
        for j, bit in enumerate(bits[i : i + 8]):
            byte |= bit << j
        data.append(byte)
    lzw = b"\x02" + gif_subblocks(bytes(data))
    comment = b"\x21\xfe" + gif_subblocks(b"made by hexplore testdata generator")
    with open(path, "wb") as f:
        f.write(b"GIF89a" + lsd + gct + netscape + gce + img_desc + lzw + comment + b"\x3b")


def make_wav(path: str) -> None:
    rate = 8000
    seconds = 0.05
    n = int(rate * seconds)
    samples = b"".join(
        struct.pack("<h", int(12000 * math.sin(2 * math.pi * 440 * t / rate)))
        for t in range(n)
    )
    fmt = struct.pack("<HHIIHH", 1, 1, rate, rate * 2, 2, 16)

    def chunk(cid: bytes, data: bytes) -> bytes:
        out = cid + struct.pack("<I", len(data)) + data
        if len(data) % 2:
            out += b"\x00"
        return out

    def info_sub(cid: bytes, text: bytes) -> bytes:
        data = text + b"\x00"
        out = cid + struct.pack("<I", len(data)) + data
        if len(data) % 2:
            out += b"\x00"
        return out

    info = b"INFO" + info_sub(b"INAM", b"440 Hz beep") + info_sub(b"ISFT", b"hexplore")
    body = b"WAVE" + chunk(b"fmt ", fmt) + chunk(b"data", samples) + chunk(b"LIST", info)
    with open(path, "wb") as f:
        f.write(b"RIFF" + struct.pack("<I", len(body)) + body)


def make_zip(path: str) -> None:
    with zipfile.ZipFile(path, "w") as z:
        info = zipfile.ZipInfo("hello.txt", date_time=(2026, 7, 19, 12, 0, 0))
        z.writestr(info, "Hello from hexplore!\n", zipfile.ZIP_STORED)
        info2 = zipfile.ZipInfo("notes/readme.md", date_time=(2026, 7, 19, 12, 0, 0))
        z.writestr(
            info2,
            "# notes\n" + "compression makes repeated text small. " * 8,
            zipfile.ZIP_DEFLATED,
        )
        z.comment = b"made by hexplore testdata generator"


def main() -> None:
    os.makedirs(OUT, exist_ok=True)
    make_png(os.path.join(OUT, "sample.png"))
    make_gif(os.path.join(OUT, "sample.gif"))
    make_wav(os.path.join(OUT, "sample.wav"))
    make_zip(os.path.join(OUT, "sample.zip"))
    print("wrote sample.png / sample.gif / sample.wav / sample.zip")


if __name__ == "__main__":
    main()
