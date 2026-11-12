const std = @import("std");
const core = @import("core.zig");
const render = @import("render.zig");
const png = @import("formats/png.zig");
const gif = @import("formats/gif.zig");
const wav = @import("formats/wav.zig");
const zip = @import("formats/zip.zig");

const testing = std.testing;

fn parseWith(def: core.FormatDef, bytes: []const u8, arena: std.mem.Allocator) ![]core.Region {
    var sink = core.Sink.init(arena);
    try def.parse(bytes, &sink);
    return sink.regions.items;
}

/// Every emitted region must lie inside the file and regions must be
/// ordered by offset (the renderer depends on this).
fn checkInvariants(regions: []const core.Region, file_len: usize) !void {
    var prev: usize = 0;
    for (regions) |r| {
        try testing.expect(r.offset <= file_len);
        try testing.expect(r.offset + r.len <= file_len);
        try testing.expect(r.offset >= prev);
        prev = r.offset;
    }
}

fn hasLabelContaining(regions: []const core.Region, needle: []const u8) bool {
    for (regions) |r| {
        if (std.mem.indexOf(u8, r.label, needle) != null) return true;
    }
    return false;
}

/// Minimal valid 1x1 PNG (grayscale, one IDAT) built at comptime-known
/// offsets; CRCs computed at runtime so the test doubles as a CRC check.
fn tinyPng(arena: std.mem.Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    const w = &buf;
    try w.appendSlice(arena, &[_]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' });
    // IHDR: 1x1, 8-bit grayscale.
    try appendChunk(arena, w, "IHDR", &[_]u8{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 0, 0, 0, 0 });
    // IDAT: zlib stream of one scanline (filter 0 + one gray byte).
    try appendChunk(arena, w, "IDAT", &[_]u8{ 0x78, 0x9c, 0x62, 0x60, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01 });
    try appendChunk(arena, w, "IEND", &[_]u8{});
    return buf.items;
}

fn appendChunk(arena: std.mem.Allocator, w: *std.ArrayList(u8), chunk_type: []const u8, data: []const u8) !void {
    var len_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &len_bytes, @intCast(data.len), .big);
    try w.appendSlice(arena, &len_bytes);
    const type_start = w.items.len;
    try w.appendSlice(arena, chunk_type);
    try w.appendSlice(arena, data);
    const crc = std.hash.Crc32.hash(w.items[type_start..]);
    var crc_bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &crc_bytes, crc, .big);
    try w.appendSlice(arena, &crc_bytes);
}

test "png: valid file is fully annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try tinyPng(arena);
    try testing.expect(png.def.detect(bytes));
    try testing.expect(!gif.def.detect(bytes));
    try testing.expect(!wav.def.detect(bytes));

    const regions = try parseWith(png.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "PNG signature"));
    try testing.expect(hasLabelContaining(regions, "width = 1 px"));
    try testing.expect(hasLabelContaining(regions, "grayscale"));
    try testing.expect(hasLabelContaining(regions, "(valid)"));
    try testing.expect(!hasLabelContaining(regions, "MISMATCH"));
}

test "png: corrupted CRC is reported" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try tinyPng(arena);
    bytes[bytes.len - 1] ^= 0xff; // flip a bit in the IEND CRC
    const regions = try parseWith(png.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "MISMATCH"));
}

test "png: truncated file does not crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try tinyPng(arena);
    var cut: usize = 8;
    while (cut < full.len) : (cut += 1) {
        const regions = try parseWith(png.def, full[0..cut], arena);
        try checkInvariants(regions, cut);
    }
}

// Classic hand-crafted 1x1 transparent GIF89a.
const tiny_gif = [_]u8{
    'G', 'I', 'F', '8', '9', 'a',
    0x01, 0x00, 0x01, 0x00, // 1x1 canvas
    0x80, 0x00, 0x00, // GCT flag set, 2 colors
    0x00, 0x00, 0x00, 0xff, 0xff, 0xff, // GCT: black, white
    0x21, 0xf9, 0x04, 0x01, 0x0a, 0x00, 0x00, 0x00, // GCE: transparent, 100ms
    0x2c, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, // image descriptor
    0x02, 0x02, 0x44, 0x01, 0x00, // LZW min code 2, 2-byte sub-block, terminator
    0x3b, // trailer
};

test "gif: valid file is fully annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(gif.def.detect(&tiny_gif));
    const regions = try parseWith(gif.def, &tiny_gif, arena);
    try checkInvariants(regions, tiny_gif.len);
    try testing.expect(hasLabelContaining(regions, "GIF89a"));
    try testing.expect(hasLabelContaining(regions, "Global Color Table"));
    try testing.expect(hasLabelContaining(regions, "frame delay = 10"));
    try testing.expect(hasLabelContaining(regions, "trailer"));

    // Every byte accounted for: merged regions must cover the whole file.
    var covered: usize = 0;
    for (regions) |r| {
        const end = r.offset + r.len;
        if (end > covered) covered = end;
    }
    try testing.expectEqual(tiny_gif.len, covered);
}

test "gif: truncated file does not crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cut: usize = 6;
    while (cut < tiny_gif.len) : (cut += 1) {
        const regions = try parseWith(gif.def, tiny_gif[0..cut], arena);
        try checkInvariants(regions, cut);
    }
}

fn tinyWav(arena: std.mem.Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    const sample_data = [_]u8{ 0x00, 0x00, 0xff, 0x7f, 0x00, 0x80, 0x00, 0x00 };
    var fmt_chunk: [16]u8 = undefined;
    std.mem.writeInt(u16, fmt_chunk[0..2], 1, .little); // PCM
    std.mem.writeInt(u16, fmt_chunk[2..4], 1, .little); // mono
    std.mem.writeInt(u32, fmt_chunk[4..8], 8000, .little);
    std.mem.writeInt(u32, fmt_chunk[8..12], 16000, .little);
    std.mem.writeInt(u16, fmt_chunk[12..14], 2, .little);
    std.mem.writeInt(u16, fmt_chunk[14..16], 16, .little);

    const riff_size: u32 = 4 + (8 + fmt_chunk.len) + (8 + sample_data.len);
    try buf.appendSlice(arena, "RIFF");
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, riff_size, .little);
    try buf.appendSlice(arena, &tmp);
    try buf.appendSlice(arena, "WAVE");
    try buf.appendSlice(arena, "fmt ");
    std.mem.writeInt(u32, &tmp, fmt_chunk.len, .little);
    try buf.appendSlice(arena, &tmp);
    try buf.appendSlice(arena, &fmt_chunk);
    try buf.appendSlice(arena, "data");
    std.mem.writeInt(u32, &tmp, sample_data.len, .little);
    try buf.appendSlice(arena, &tmp);
    try buf.appendSlice(arena, &sample_data);
    return buf.items;
}

test "wav: valid file is fully annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try tinyWav(arena);
    try testing.expect(wav.def.detect(bytes));
    const regions = try parseWith(wav.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "RIFF"));
    try testing.expect(hasLabelContaining(regions, "checks out"));
    try testing.expect(hasLabelContaining(regions, "sample rate = 8000 Hz"));
    try testing.expect(hasLabelContaining(regions, "PCM"));
    try testing.expect(hasLabelContaining(regions, "sample data"));
}

test "wav: truncated file does not crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try tinyWav(arena);
    var cut: usize = 12;
    while (cut < full.len) : (cut += 1) {
        const regions = try parseWith(wav.def, full[0..cut], arena);
        try checkInvariants(regions, cut);
    }
}

/// Minimal complete ZIP: one stored entry "a.txt" = "hi", one central
/// directory entry, and the end record. Offsets are hand-computed:
/// local header 30 + 5 (name) + 2 (data) = 37, central entry 46 + 5 = 51.
fn tinyZip(arena: std.mem.Allocator) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    const crc = std.hash.Crc32.hash("hi");
    var tmp4: [4]u8 = undefined;
    var tmp2: [2]u8 = undefined;

    // Local file header.
    try buf.appendSlice(arena, "PK\x03\x04");
    try buf.appendSlice(arena, &[_]u8{ 20, 0, 0, 0, 0, 0 }); // version, flags, method=stored
    try buf.appendSlice(arena, &[_]u8{ 0x21, 0x84, 0x32, 0x5b }); // dos time/date
    std.mem.writeInt(u32, &tmp4, crc, .little);
    try buf.appendSlice(arena, &tmp4);
    try buf.appendSlice(arena, &[_]u8{ 2, 0, 0, 0, 2, 0, 0, 0 }); // sizes
    try buf.appendSlice(arena, &[_]u8{ 5, 0, 0, 0 }); // name len 5, extra 0
    try buf.appendSlice(arena, "a.txt");
    try buf.appendSlice(arena, "hi");

    // Central directory entry (offset 37).
    const cd_off = buf.items.len;
    try buf.appendSlice(arena, "PK\x01\x02");
    try buf.appendSlice(arena, &[_]u8{ 20, 3, 20, 0, 0, 0, 0, 0 }); // made by unix, needed, flags, method
    try buf.appendSlice(arena, &[_]u8{ 0x21, 0x84, 0x32, 0x5b });
    std.mem.writeInt(u32, &tmp4, crc, .little);
    try buf.appendSlice(arena, &tmp4);
    try buf.appendSlice(arena, &[_]u8{ 2, 0, 0, 0, 2, 0, 0, 0 });
    try buf.appendSlice(arena, &[_]u8{ 5, 0, 0, 0, 0, 0 }); // name/extra/comment lens
    try buf.appendSlice(arena, &[_]u8{ 0, 0, 0, 0 }); // disk, internal attrs
    try buf.appendSlice(arena, &[_]u8{ 0, 0, 0xa4, 0x81 }); // external attrs (0644 unix)
    try buf.appendSlice(arena, &[_]u8{ 0, 0, 0, 0 }); // local header offset
    try buf.appendSlice(arena, "a.txt");
    const cd_size = buf.items.len - cd_off;

    // End of central directory.
    try buf.appendSlice(arena, "PK\x05\x06");
    try buf.appendSlice(arena, &[_]u8{ 0, 0, 0, 0, 1, 0, 1, 0 });
    std.mem.writeInt(u32, &tmp4, @intCast(cd_size), .little);
    try buf.appendSlice(arena, &tmp4);
    std.mem.writeInt(u32, &tmp4, @intCast(cd_off), .little);
    try buf.appendSlice(arena, &tmp4);
    std.mem.writeInt(u16, &tmp2, 0, .little);
    try buf.appendSlice(arena, &tmp2);
    return buf.items;
}

test "zip: valid archive is fully annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try tinyZip(arena);
    try testing.expect(zip.def.detect(bytes));
    try testing.expect(!png.def.detect(bytes));

    const regions = try parseWith(zip.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "local file header"));
    try testing.expect(hasLabelContaining(regions, "file name = \"a.txt\""));
    try testing.expect(hasLabelContaining(regions, "stored, no compression"));
    try testing.expect(hasLabelContaining(regions, "central directory entry"));
    try testing.expect(hasLabelContaining(regions, "end of central directory"));
    try testing.expect(hasLabelContaining(regions, "total entries = 1"));
    try testing.expect(!hasLabelContaining(regions, "truncated"));

    var covered: usize = 0;
    for (regions) |r| {
        const end = r.offset + r.len;
        if (end > covered) covered = end;
    }
    try testing.expectEqual(bytes.len, covered);
}

test "zip: empty archive (end record only)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = "PK\x05\x06" ++ "\x00" ** 18;
    try testing.expect(zip.def.detect(bytes));
    const regions = try parseWith(zip.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "end of central directory"));
}

test "zip: lying size fields are flagged, never over-read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try tinyZip(arena);
    // Claim a huge compressed size in the local header (offset 18).
    std.mem.writeInt(u32, bytes[18..22], 0xffff_ffff, .little);
    const regions = try parseWith(zip.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "truncated"));
}

test "zip: truncated archive does not crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const full = try tinyZip(arena);
    var cut: usize = 4;
    while (cut < full.len) : (cut += 1) {
        const regions = try parseWith(zip.def, full[0..cut], arena);
        try checkInvariants(regions, cut);
    }
}

test "render: writes one line per region without color" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bytes = try tinyPng(arena);
    var sink = core.Sink.init(arena);
    try png.def.parse(bytes, &sink);

    var out: std.Io.Writer.Allocating = .init(arena);
    try render.render(&out.writer, bytes, sink.regions.items, .{ .color = false });
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "PNG signature") != null);
    try testing.expect(std.mem.indexOf(u8, text, "00000000") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\x1b[") == null);
}

// Fixtures: the files from scripts/gen_testdata.py, as byte arrays.

const sample_jpeg = [_]u8{
    0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x01, 0x00, 0x48,
    0x00, 0x48, 0x00, 0x00, 0xff, 0xe1, 0x00, 0x16, 0x45, 0x78, 0x69, 0x66, 0x00, 0x00, 0x4d, 0x4d,
    0x00, 0x2a, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xfe, 0x00, 0x11,
    0x68, 0x65, 0x78, 0x70, 0x6c, 0x6f, 0x72, 0x65, 0x20, 0x73, 0x61, 0x6d, 0x70, 0x6c, 0x65, 0xff,
    0xdb, 0x00, 0x43, 0x00, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01, 0x01,
    0x01, 0x01, 0x01, 0x01, 0xff, 0xc0, 0x00, 0x0b, 0x08, 0x00, 0x08, 0x00, 0x08, 0x01, 0x01, 0x11,
    0x00, 0xff, 0xc4, 0x00, 0x14, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xc4, 0x00, 0x14, 0x10, 0x01, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff, 0xda, 0x00,
    0x08, 0x01, 0x01, 0x00, 0x00, 0x3f, 0x00, 0x3f, 0xff, 0xd9,
};

const sample_pdf = [_]u8{
    0x25, 0x50, 0x44, 0x46, 0x2d, 0x31, 0x2e, 0x37, 0x0a, 0x25, 0xe2, 0xe3, 0xcf, 0xd3, 0x0a, 0x31,
    0x20, 0x30, 0x20, 0x6f, 0x62, 0x6a, 0x0a, 0x3c, 0x3c, 0x20, 0x2f, 0x54, 0x79, 0x70, 0x65, 0x20,
    0x2f, 0x43, 0x61, 0x74, 0x61, 0x6c, 0x6f, 0x67, 0x20, 0x2f, 0x50, 0x61, 0x67, 0x65, 0x73, 0x20,
    0x32, 0x20, 0x30, 0x20, 0x52, 0x20, 0x3e, 0x3e, 0x0a, 0x65, 0x6e, 0x64, 0x6f, 0x62, 0x6a, 0x0a,
    0x32, 0x20, 0x30, 0x20, 0x6f, 0x62, 0x6a, 0x0a, 0x3c, 0x3c, 0x20, 0x2f, 0x54, 0x79, 0x70, 0x65,
    0x20, 0x2f, 0x50, 0x61, 0x67, 0x65, 0x73, 0x20, 0x2f, 0x4b, 0x69, 0x64, 0x73, 0x20, 0x5b, 0x33,
    0x20, 0x30, 0x20, 0x52, 0x5d, 0x20, 0x2f, 0x43, 0x6f, 0x75, 0x6e, 0x74, 0x20, 0x31, 0x20, 0x3e,
    0x3e, 0x0a, 0x65, 0x6e, 0x64, 0x6f, 0x62, 0x6a, 0x0a, 0x33, 0x20, 0x30, 0x20, 0x6f, 0x62, 0x6a,
    0x0a, 0x3c, 0x3c, 0x20, 0x2f, 0x54, 0x79, 0x70, 0x65, 0x20, 0x2f, 0x50, 0x61, 0x67, 0x65, 0x20,
    0x2f, 0x50, 0x61, 0x72, 0x65, 0x6e, 0x74, 0x20, 0x32, 0x20, 0x30, 0x20, 0x52, 0x20, 0x2f, 0x4d,
    0x65, 0x64, 0x69, 0x61, 0x42, 0x6f, 0x78, 0x20, 0x5b, 0x30, 0x20, 0x30, 0x20, 0x36, 0x31, 0x32,
    0x20, 0x37, 0x39, 0x32, 0x5d, 0x20, 0x2f, 0x43, 0x6f, 0x6e, 0x74, 0x65, 0x6e, 0x74, 0x73, 0x20,
    0x34, 0x20, 0x30, 0x20, 0x52, 0x20, 0x2f, 0x52, 0x65, 0x73, 0x6f, 0x75, 0x72, 0x63, 0x65, 0x73,
    0x20, 0x3c, 0x3c, 0x20, 0x2f, 0x46, 0x6f, 0x6e, 0x74, 0x20, 0x3c, 0x3c, 0x20, 0x2f, 0x46, 0x31,
    0x20, 0x35, 0x20, 0x30, 0x20, 0x52, 0x20, 0x3e, 0x3e, 0x20, 0x3e, 0x3e, 0x20, 0x3e, 0x3e, 0x0a,
    0x65, 0x6e, 0x64, 0x6f, 0x62, 0x6a, 0x0a, 0x34, 0x20, 0x30, 0x20, 0x6f, 0x62, 0x6a, 0x0a, 0x3c,
    0x3c, 0x20, 0x2f, 0x4c, 0x65, 0x6e, 0x67, 0x74, 0x68, 0x20, 0x33, 0x39, 0x20, 0x3e, 0x3e, 0x0a,
    0x73, 0x74, 0x72, 0x65, 0x61, 0x6d, 0x0a, 0x42, 0x54, 0x20, 0x2f, 0x46, 0x31, 0x20, 0x32, 0x34,
    0x20, 0x54, 0x66, 0x20, 0x37, 0x32, 0x20, 0x37, 0x32, 0x30, 0x20, 0x54, 0x64, 0x20, 0x28, 0x68,
    0x65, 0x78, 0x70, 0x6c, 0x6f, 0x72, 0x65, 0x29, 0x20, 0x54, 0x6a, 0x20, 0x45, 0x54, 0x0a, 0x65,
    0x6e, 0x64, 0x73, 0x74, 0x72, 0x65, 0x61, 0x6d, 0x0a, 0x65, 0x6e, 0x64, 0x6f, 0x62, 0x6a, 0x0a,
    0x35, 0x20, 0x30, 0x20, 0x6f, 0x62, 0x6a, 0x0a, 0x3c, 0x3c, 0x20, 0x2f, 0x54, 0x79, 0x70, 0x65,
    0x20, 0x2f, 0x46, 0x6f, 0x6e, 0x74, 0x20, 0x2f, 0x53, 0x75, 0x62, 0x74, 0x79, 0x70, 0x65, 0x20,
    0x2f, 0x54, 0x79, 0x70, 0x65, 0x31, 0x20, 0x2f, 0x42, 0x61, 0x73, 0x65, 0x46, 0x6f, 0x6e, 0x74,
    0x20, 0x2f, 0x48, 0x65, 0x6c, 0x76, 0x65, 0x74, 0x69, 0x63, 0x61, 0x20, 0x3e, 0x3e, 0x0a, 0x65,
    0x6e, 0x64, 0x6f, 0x62, 0x6a, 0x0a, 0x78, 0x72, 0x65, 0x66, 0x0a, 0x30, 0x20, 0x36, 0x0a, 0x30,
    0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x20, 0x36, 0x35, 0x35, 0x33, 0x35, 0x20,
    0x66, 0x0d, 0x0a, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x31, 0x35, 0x20, 0x30, 0x30,
    0x30, 0x30, 0x30, 0x20, 0x6e, 0x0d, 0x0a, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x36,
    0x34, 0x20, 0x30, 0x30, 0x30, 0x30, 0x30, 0x20, 0x6e, 0x0d, 0x0a, 0x30, 0x30, 0x30, 0x30, 0x30,
    0x30, 0x30, 0x31, 0x32, 0x31, 0x20, 0x30, 0x30, 0x30, 0x30, 0x30, 0x20, 0x6e, 0x0d, 0x0a, 0x30,
    0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x32, 0x34, 0x37, 0x20, 0x30, 0x30, 0x30, 0x30, 0x30, 0x20,
    0x6e, 0x0d, 0x0a, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x30, 0x33, 0x33, 0x36, 0x20, 0x30, 0x30,
    0x30, 0x30, 0x30, 0x20, 0x6e, 0x0d, 0x0a, 0x74, 0x72, 0x61, 0x69, 0x6c, 0x65, 0x72, 0x0a, 0x3c,
    0x3c, 0x20, 0x2f, 0x53, 0x69, 0x7a, 0x65, 0x20, 0x36, 0x20, 0x2f, 0x52, 0x6f, 0x6f, 0x74, 0x20,
    0x31, 0x20, 0x30, 0x20, 0x52, 0x20, 0x3e, 0x3e, 0x0a, 0x73, 0x74, 0x61, 0x72, 0x74, 0x78, 0x72,
    0x65, 0x66, 0x0a, 0x34, 0x30, 0x36, 0x0a, 0x25, 0x25, 0x45, 0x4f, 0x46, 0x0a,
};

const sample_elf = [_]u8{
    0x7f, 0x45, 0x4c, 0x46, 0x02, 0x01, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x02, 0x00, 0x3e, 0x00, 0x01, 0x00, 0x00, 0x00, 0x78, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x98, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x38, 0x00, 0x01, 0x00, 0x40, 0x00, 0x03, 0x00, 0x02, 0x00,
    0x01, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x81, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x81, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x10, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xb8, 0x3c, 0x00, 0x00, 0x00, 0x31, 0xff, 0x0f,
    0x05, 0x00, 0x2e, 0x74, 0x65, 0x78, 0x74, 0x00, 0x2e, 0x73, 0x68, 0x73, 0x74, 0x72, 0x74, 0x61,
    0x62, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
    0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x78, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x78, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x07, 0x00, 0x00, 0x00, 0x03, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x81, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x11, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};

const sample_wasm = [_]u8{
    0x00, 0x61, 0x73, 0x6d, 0x01, 0x00, 0x00, 0x00, 0x01, 0x07, 0x01, 0x60, 0x02, 0x7f, 0x7f, 0x01,
    0x7f, 0x03, 0x02, 0x01, 0x00, 0x05, 0x03, 0x01, 0x00, 0x01, 0x07, 0x10, 0x02, 0x03, 0x61, 0x64,
    0x64, 0x00, 0x00, 0x06, 0x6d, 0x65, 0x6d, 0x6f, 0x72, 0x79, 0x02, 0x00, 0x0a, 0x09, 0x01, 0x07,
    0x00, 0x20, 0x00, 0x20, 0x01, 0x6a, 0x0b, 0x00, 0x0f, 0x08, 0x68, 0x65, 0x78, 0x70, 0x6c, 0x6f,
    0x72, 0x65, 0x73, 0x61, 0x6d, 0x70, 0x6c, 0x65,
};

const jpeg = @import("formats/jpeg.zig");
const pdf = @import("formats/pdf.zig");
const elf = @import("formats/elf.zig");
const wasm = @import("formats/wasm.zig");
const root = @import("root.zig");

fn noWarnings(regions: []const core.Region) bool {
    for (regions) |r| {
        if (r.kind == .warning) return false;
    }
    return true;
}

test "jpeg: sample is fully annotated" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(jpeg.def.detect(&sample_jpeg));
    const regions = try parseWith(jpeg.def, &sample_jpeg, arena);
    try checkInvariants(regions, sample_jpeg.len);
    try testing.expect(noWarnings(regions));
    for ([_][]const u8{ "SOI", "JFIF version 1.01", "byte order \"MM\"", "comment: \"hexplore sample\"", "width = 8 px", "grayscale", "DC (", "entropy-coded data: 1 bytes", "EOI" }) |needle| {
        try testing.expect(hasLabelContaining(regions, needle));
    }
}

test "jpeg: bytes after EOI are flagged" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = try std.mem.concat(arena, u8, &.{ &sample_jpeg, "hidden" });
    const regions = try parseWith(jpeg.def, bytes, arena);
    try checkInvariants(regions, bytes.len);
    try testing.expect(hasLabelContaining(regions, "6 bytes after EOI"));
}

test "pdf: sample offsets check out" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(pdf.def.detect(&sample_pdf));
    const regions = try parseWith(pdf.def, &sample_pdf, arena);
    try checkInvariants(regions, sample_pdf.len);
    try testing.expect(noWarnings(regions));
    for ([_][]const u8{ "PDF version 1.7", "/Catalog (the document root)", "object 4 generation 0", "stream data: 39 bytes", "/Length checks out", "object 5: in use at offset", "(checks out)", "/Size 6", "points at the xref table", "%%EOF" }) |needle| {
        try testing.expect(hasLabelContaining(regions, needle));
    }
}

test "pdf: wrong xref offsets and stream lengths are reported" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const bad_len = try arena.dupe(u8, &sample_pdf);
    const at = std.mem.indexOf(u8, bad_len, "/Length 39").?;
    bad_len[at + 8] = '4'; // /Length 49
    var regions = try parseWith(pdf.def, bad_len, arena);
    try checkInvariants(regions, bad_len.len);
    try testing.expect(hasLabelContaining(regions, "MISMATCH: /Length is 49"));
    try testing.expect(hasLabelContaining(regions, "stream data: 39 bytes"));

    const bad_xref = try arena.dupe(u8, &sample_pdf);
    const entry = std.mem.indexOf(u8, bad_xref, "0000000015 00000 n").?;
    bad_xref[entry + 9] = '6'; // object 1 now claims offset 16
    regions = try parseWith(pdf.def, bad_xref, arena);
    try testing.expect(hasLabelContaining(regions, "object 1: offset 16 -- MISMATCH"));

    const bad_start = try arena.dupe(u8, &sample_pdf);
    const sx = std.mem.indexOf(u8, bad_start, "startxref\n406").?;
    bad_start[sx + 12] = '7';
    regions = try parseWith(pdf.def, bad_start, arena);
    try testing.expect(hasLabelContaining(regions, "xref offset = 407 -- MISMATCH"));
}

test "elf: sample header, segments, and sections" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(elf.def.detect(&sample_elf));
    const regions = try parseWith(elf.def, &sample_elf, arena);
    try checkInvariants(regions, sample_elf.len);
    try testing.expect(noWarnings(regions));
    for ([_][]const u8{ "64-bit", "little-endian", "x86-64", "entry point = 0x400078", "program header 0: LOAD r-x", "section \".text\" (PROGBITS, machine code): 9 bytes", "section header 2: \".shstrtab\" STRTAB", "zero padding" }) |needle| {
        try testing.expect(hasLabelContaining(regions, needle));
    }
}

test "wasm: sample sections, types, exports, and code" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(wasm.def.detect(&sample_wasm));
    const regions = try parseWith(wasm.def, &sample_wasm, arena);
    try checkInvariants(regions, sample_wasm.len);
    try testing.expect(noWarnings(regions));
    for ([_][]const u8{ "version = 1", "type 0: func (i32, i32) -> (i32)", "memory 0: at least 1 pages (64 KiB)", "export \"add\" = function 0", "export \"memory\" = memory 0", "body 0 size = 7 bytes", "custom section name \"hexplore\"" }) |needle| {
        try testing.expect(hasLabelContaining(regions, needle));
    }
}

test "wasm: multi-byte LEB128 sizes and out-of-order sections" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A custom section whose size 130 needs two LEB128 bytes (0x82 0x01),
    // then a type section after a code section.
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendSlice(arena, "\x00asm\x01\x00\x00\x00");
    try bytes.appendSlice(arena, &[_]u8{ 0, 0x82, 0x01, 1, 'x' });
    try bytes.appendNTimes(arena, 'y', 128);
    try bytes.appendSlice(arena, &[_]u8{ 10, 1, 0, 1, 1, 0 });
    const regions = try parseWith(wasm.def, bytes.items, arena);
    try checkInvariants(regions, bytes.items.len);
    try testing.expect(hasLabelContaining(regions, "section size = 130 bytes (LEB128, 2 bytes)"));
    try testing.expect(hasLabelContaining(regions, "out of order"));
}

test "new formats: every truncation and random noise parse without crashing" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { def: core.FormatDef, bytes: []const u8 };
    const cases = [_]Case{
        .{ .def = jpeg.def, .bytes = &sample_jpeg },
        .{ .def = pdf.def, .bytes = &sample_pdf },
        .{ .def = elf.def, .bytes = &sample_elf },
        .{ .def = wasm.def, .bytes = &sample_wasm },
    };
    var prng = std.Random.DefaultPrng.init(20261112);
    const random = prng.random();
    for (cases) |c| {
        for (0..c.bytes.len) |cut| {
            const regions = try parseWith(c.def, c.bytes[0..cut], arena);
            try checkInvariants(regions, cut);
        }
        // Flip random bytes after the magic, many times over.
        for (0..300) |_| {
            const mutated = try arena.dupe(u8, c.bytes);
            for (0..4) |_| {
                const i = random.intRangeLessThan(usize, 8, mutated.len);
                mutated[i] = random.int(u8);
            }
            const regions = try parseWith(c.def, mutated, arena);
            try checkInvariants(regions, mutated.len);
        }
    }
}

test "detection picks the right format for each sample" {
    try testing.expectEqualStrings("jpeg", root.detect(&sample_jpeg).?.id);
    try testing.expectEqualStrings("pdf", root.detect(&sample_pdf).?.id);
    try testing.expectEqualStrings("elf", root.detect(&sample_elf).?.id);
    try testing.expectEqualStrings("wasm", root.detect(&sample_wasm).?.id);
}

test "review regressions: crafted inputs that used to panic or misreport" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // JPEG: an Exif IFD0 offset of 0xffffffff.
    const exif_bad = [_]u8{ 0xff, 0xd8, 0xff, 0xe1, 0x00, 0x12, 'E', 'x', 'i', 'f', 0, 0, 'M', 'M', 0, 42, 0xff, 0xff, 0xff, 0xff, 0, 0, 0xff, 0xd9 };
    var regions = try parseWith(jpeg.def, &exif_bad, arena);
    try checkInvariants(regions, exif_bad.len);
    try testing.expect(hasLabelContaining(regions, "IFD0 offset points outside"));

    // PDF: an xref subsection whose numbers overflow.
    const xref_big = "%PDF-1.7\nxref\n9999999999999999999 9999999999999999999\n";
    regions = try parseWith(pdf.def, xref_big, arena);
    try checkInvariants(regions, xref_big.len);

    // PDF: "endobj" inside a string is not the keyword.
    const str_obj = "%PDF-1.7\n1 0 obj\n(endobj) \nendobj\n";
    regions = try parseWith(pdf.def, str_obj, arena);
    try checkInvariants(regions, str_obj.len);
    try testing.expect(!hasLabelContaining(regions, "unrecognized"));
    try testing.expect(hasLabelContaining(regions, "(endobj)"));

    // PDF: a filter array is shown, not "none (raw)".
    const filtered = "%PDF-1.7\n1 0 obj\n<< /Length 2 /Filter [/ASCIIHexDecode] >>\nstream\n41\nendstream\nendobj\n";
    regions = try parseWith(pdf.def, filtered, arena);
    try testing.expect(hasLabelContaining(regions, "/Filter [/ASCIIHexDecode]"));

    // PDF: an xref entry with the wrong generation does not check out.
    const pdf_gen = try arena.dupe(u8, &sample_pdf);
    const entry = std.mem.indexOf(u8, pdf_gen, "0000000015 00000 n").?;
    pdf_gen[entry + 15] = '1';
    regions = try parseWith(pdf.def, pdf_gen, arena);
    try testing.expect(hasLabelContaining(regions, "object 1: offset 15 -- MISMATCH"));

    // WASM: an over-long LEB128 in memory limits.
    var leb: std.ArrayList(u8) = .empty;
    try leb.appendSlice(arena, "\x00asm\x01\x00\x00\x00\x05\x0c\x01\x00");
    try leb.appendNTimes(arena, 0x80, 10);
    regions = try parseWith(wasm.def, leb.items, arena);
    try checkInvariants(regions, leb.items.len);

    // WASM: memory64 limits beyond u32.
    const mem64 = "\x00asm\x01\x00\x00\x00\x05\x08\x01\x05\x00\x80\x80\x80\x80\x10";
    regions = try parseWith(wasm.def, mem64, arena);
    try checkInvariants(regions, mem64.len);
    try testing.expect(hasLabelContaining(regions, "0 to 4294967296 pages"));

    // ELF: zero-length notes must not send later regions backwards.
    var elf_bad = [_]u8{0} ** 192;
    @memcpy(elf_bad[0..8], "\x7fELF\x02\x01\x01\x00");
    std.mem.writeInt(u64, elf_bad[32..40], 100, .little); // phoff
    std.mem.writeInt(u64, elf_bad[40..48], 128, .little); // shoff
    std.mem.writeInt(u16, elf_bad[54..56], 0, .little); // phentsize
    std.mem.writeInt(u16, elf_bad[56..58], 1, .little); // phnum
    std.mem.writeInt(u16, elf_bad[58..60], 64, .little); // shentsize
    std.mem.writeInt(u16, elf_bad[60..62], 1, .little); // shnum
    regions = try parseWith(elf.def, &elf_bad, arena);
    try checkInvariants(regions, elf_bad.len);

    // ELF: extended section numbering takes the count from section 0.
    const ext = try arena.dupe(u8, &sample_elf);
    std.mem.writeInt(u16, ext[60..62], 0, .little); // e_shnum = 0
    const shoff = std.mem.readInt(u64, ext[40..48], .little);
    std.mem.writeInt(u64, ext[@intCast(shoff + 32)..][0..8], 3, .little); // sh_size of section 0
    regions = try parseWith(elf.def, ext, arena);
    try checkInvariants(regions, ext.len);
    try testing.expect(hasLabelContaining(regions, "extended numbering: 3 sections"));
    try testing.expect(hasLabelContaining(regions, "section \".text\""));
}
