# hexplore

An annotated hex dump that teaches binary file formats.

`hexplore image.png` prints a hex dump where every byte range is labeled and
colored: "PNG signature", "chunk length", "width = 800 px", "CRC-32 (valid)"...
chunk by chunk. Instead of a wall of bytes you see the file's anatomy.

```
00000000  89 50 4e 47 0d 0a 1a 0a       .PNG....  PNG signature: \x89 'PNG' \r \n \x1a \n
00000008  00 00 00 0d                   ....      chunk length = 13 (bytes of data, big-endian)
0000000c  49 48 44 52                   IHDR      chunk type "IHDR" -- image header [critical]
00000010  00 00 00 08                   ....        width = 8 px
00000014  00 00 00 08                   ....        height = 8 px
00000018  08                            .           bit depth = 8 bits per sample
00000019  02                            .           color type = 2 (truecolor RGB)
...
0000001d  4b 6d 29 dc                   Km).      CRC-32 of type+data = 0x4b6d29dc (valid)
```

hexplore is an educational format inspector: read-only, offline, and a plain
scrolling dump (no TUI). It also flags problems as it goes: CRC mismatches,
truncated chunks, size fields that disagree with the file, and bytes hiding
after the end-of-file marker.

## Supported formats

| id  | format | what you learn |
|-----|--------|----------------|
| png | PNG image | chunk framing, big-endian lengths, CRC-32, IHDR/pHYs/tEXt fields |
| gif | GIF image | logical screen descriptor, color tables, sub-block chains, GIF89a extensions |
| wav | WAV audio | RIFF container, little-endian chunks, fmt fields, word-alignment padding |
| zip | ZIP archive | PK records, local headers vs central directory, MS-DOS timestamps, end record |
| jpeg | JPEG image | marker segments, JFIF and Exif (a TIFF header inside), quantization and Huffman tables, frame and scan headers, entropy-coded data with stuffed FF 00 bytes, bytes hiding after EOI |
| pdf | PDF document | the header and binary comment, numbered objects, stream `/Length` checked against the bytes, the xref table with every offset checked, trailer, `startxref`, `%%EOF`, incremental updates |
| elf | ELF executable or object | 32/64-bit and byte order from e_ident, the header fields, program headers (segments with rwx and file-to-memory mapping), section contents named through `.shstrtab`, section headers |
| wasm | WebAssembly module | the `\0asm` header, sections with LEB128 sizes, function signatures, imports and exports, memory limits, function bodies, custom sections, section order |

Unknown formats fall back to a plain hex dump. Run `hexplore --list` for the
registry.

## Usage

```
hexplore [options] <file>

  -f, --format <id>   force a format instead of magic-byte detection
      --list          list supported formats
      --full          show all payload bytes (long data is elided by default)
      --no-color      disable ANSI colors (the NO_COLOR env var works too)
  -h, --help          show this help
  -V, --version       show version
```

Colors are automatically disabled when stdout is not a terminal.

Reading the dump:

- column 1: file offset (hex)
- column 2: the raw bytes, colored by role (magic, size, type tag, field, data, checksum, padding, warning)
- column 3: ASCII view
- column 4: what those bytes mean; indentation shows nesting (chunk -> field)

Long payload regions (pixel data, audio samples) show a short preview plus a
byte count; pass `--full` to dump everything.

## Build

Requires [Zig](https://ziglang.org/) 0.16.0.

```sh
zig build                   # binary in zig-out/bin/hexplore
zig build test              # unit tests
zig build run -- file.png   # build and run
```

Sample files to explore live in `testdata/` (regenerate them with
`python3 scripts/gen_testdata.py`).

## Adding a format

Parsers are small plugins:

1. create `src/formats/yourformat.zig` exporting a `def: core.FormatDef`
   (`id`, `name`, `description`, `detect`, `parse`),
2. register it in the `formats` list in `src/root.zig`.

A parser walks the bytes and emits labeled regions through `core.Sink`
(`add` / `addf`, with a `Kind` for coloring and a depth for indentation).
The renderer takes care of layout, gap-filling, and truncation. Parsers must
survive corrupt input: emit a `.warning` region and return instead of
erroring out.

## License

MIT
