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
