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


def make_jpeg(path: str) -> None:
    """An 8x8 mid-gray baseline JPEG with one-code Huffman tables: the scan is
    a single byte (DC difference 0, then end-of-block, padded with 1 bits)."""

    def seg(marker: int, body: bytes) -> bytes:
        return bytes((0xFF, marker)) + struct.pack(">H", len(body) + 2) + body

    tiff = b"MM" + struct.pack(">HI", 42, 8) + struct.pack(">H", 0) + struct.pack(">I", 0)
    body = (
        b"\xff\xd8"
        + seg(0xE0, b"JFIF\x00" + bytes((1, 1, 1)) + struct.pack(">HH", 72, 72) + bytes((0, 0)))
        + seg(0xE1, b"Exif\x00\x00" + tiff)
        + seg(0xFE, b"hexplore sample")
        + seg(0xDB, bytes((0,)) + bytes([1] * 64))
        + seg(0xC0, bytes((8,)) + struct.pack(">HH", 8, 8) + bytes((1, 1, 0x11, 0)))
        + seg(0xC4, bytes((0x00, 1)) + bytes(15) + bytes((0,)))
        + seg(0xC4, bytes((0x10, 1)) + bytes(15) + bytes((0,)))
        + seg(0xDA, bytes((1, 1, 0x00, 0, 63, 0)))
        + b"\x3f"
        + b"\xff\xd9"
    )
    with open(path, "wb") as f:
        f.write(body)


def make_pdf(path: str) -> None:
    """A one-page PDF whose xref offsets are computed, not typed."""
    content = b"BT /F1 24 Tf 72 720 Td (hexplore) Tj ET"
    objects = [
        b"<< /Type /Catalog /Pages 2 0 R >>",
        b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
        b"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R"
        b" /Resources << /Font << /F1 5 0 R >> >> >>",
        b"<< /Length " + str(len(content)).encode() + b" >>\nstream\n" + content + b"\nendstream",
        b"<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>",
    ]
    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, obj in enumerate(objects, start=1):
        offsets.append(len(out))
        out += b"%d 0 obj\n" % i + obj + b"\nendobj\n"
    xref = len(out)
    out += b"xref\n0 %d\n" % (len(objects) + 1)
    out += b"0000000000 65535 f\r\n"
    for off in offsets:
        out += b"%010d 00000 n\r\n" % off
    out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(objects) + 1, xref)
    with open(path, "wb") as f:
        f.write(out)


def make_elf(path: str) -> None:
    """A minimal x86-64 Linux executable: exit(0), with .text and .shstrtab."""
    base = 0x400000
    code = bytes.fromhex("b83c000000" "31ff" "0f05")  # mov eax,60; xor edi,edi; syscall
    shstrtab = b"\x00.text\x00.shstrtab\x00"
    text_off = 64 + 56
    str_off = text_off + len(code)
    sh_off = (str_off + len(shstrtab) + 7) & ~7
    ehdr = b"\x7fELF" + bytes((2, 1, 1, 0)) + bytes(8)
    ehdr += struct.pack("<HHIQQQIHHHHHH", 2, 62, 1, base + text_off, 64, sh_off, 0, 64, 56, 1, 64, 3, 2)
    phdr = struct.pack("<IIQQQQQQ", 1, 5, 0, base, base, str_off, str_off, 0x1000)
    shdrs = bytes(64)
    shdrs += struct.pack("<IIQQQQIIQQ", 1, 1, 6, base + text_off, text_off, len(code), 0, 0, 1, 0)
    shdrs += struct.pack("<IIQQQQIIQQ", 7, 3, 0, 0, str_off, len(shstrtab), 0, 0, 1, 0)
    body = ehdr + phdr + code + shstrtab
    body += bytes(sh_off - len(body)) + shdrs
    with open(path, "wb") as f:
        f.write(body)


def make_wasm(path: str) -> None:
    """(func (export "add") (param i32 i32) (result i32)) plus one memory page."""

    def section(sid: int, content: bytes) -> bytes:
        return bytes((sid, len(content))) + content

    def name(s: bytes) -> bytes:
        return bytes((len(s),)) + s

    body = (
        b"\x00asm" + struct.pack("<I", 1)
        + section(1, bytes((1, 0x60, 2, 0x7F, 0x7F, 1, 0x7F)))
        + section(3, bytes((1, 0)))
        + section(5, bytes((1, 0, 1)))
        + section(7, bytes((2,)) + name(b"add") + bytes((0, 0)) + name(b"memory") + bytes((2, 0)))
        + section(10, bytes((1, 7, 0, 0x20, 0, 0x20, 1, 0x6A, 0x0B)))
        + section(0, name(b"hexplore") + b"sample")
    )
    with open(path, "wb") as f:
        f.write(body)


def main() -> None:
    os.makedirs(OUT, exist_ok=True)
    make_png(os.path.join(OUT, "sample.png"))
    make_gif(os.path.join(OUT, "sample.gif"))
    make_wav(os.path.join(OUT, "sample.wav"))
    make_zip(os.path.join(OUT, "sample.zip"))
    make_jpeg(os.path.join(OUT, "sample.jpg"))
    make_pdf(os.path.join(OUT, "sample.pdf"))
    make_elf(os.path.join(OUT, "sample.elf"))
    make_wasm(os.path.join(OUT, "sample.wasm"))
    print("wrote sample.png / .gif / .wav / .zip / .jpg / .pdf / .elf / .wasm")


if __name__ == "__main__":
    main()
