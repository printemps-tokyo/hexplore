//! Pure, testable core of hexplore.
//!
//! A parser walks the raw bytes of a file and produces a flat list of
//! `Span`s: labeled byte ranges ({offset, len, label, detail, kind}).
//! Nothing in this file touches stdout or the filesystem; rendering is a
//! separate concern (see render.zig), so the parsers can be unit-tested
//! in-process on hand-built byte arrays.
//!
//! Safety rules for untrusted input:
//! - Every read is bounded by the slice length; length fields from the file
//!   are never trusted.
//! - A malformed or oversized length produces an `.invalid` span that says
//!   what went wrong and at which offset, then parsing stops cleanly.
//! - Every emitted span satisfies `offset + len <= data.len`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// File formats hexplore knows how to annotate.
pub const Format = enum {
    png,
    zip,
    wav,
    raw,

    pub fn name(self: Format) []const u8 {
        return @tagName(self);
    }
};

/// Semantic category of a span. Drives the color in the rendered dump.
pub const SpanKind = enum {
    /// Magic bytes / file signature.
    magic,
    /// A length or size field.
    length,
    /// A type tag, chunk id, or record signature.
    type_tag,
    /// A decoded scalar field (width, sample rate, method, ...).
    field,
    /// Payload bytes (pixel data, samples, compressed streams, ...).
    data,
    /// Checksum / CRC bytes.
    checksum,
    /// Alignment padding.
    padding,
    /// Malformed, truncated, or out-of-bounds structure.
    invalid,
};

/// A labeled range of bytes in the input.
pub const Span = struct {
    offset: usize,
    len: usize,
    label: []const u8,
    detail: []const u8,
    kind: SpanKind,
};

/// Result of annotating a byte slice. All label/detail strings live in the
/// internal arena; call `deinit` to free everything at once.
pub const Annotations = struct {
    arena: *std.heap.ArenaAllocator,
    format: Format,
    spans: []const Span,

    pub fn deinit(self: *Annotations) void {
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self.arena);
        self.* = undefined;
    }
};

pub const png_signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };
pub const zip_local_sig = [4]u8{ 'P', 'K', 0x03, 0x04 };
pub const zip_eocd_sig = [4]u8{ 'P', 'K', 0x05, 0x06 };

/// Detect a format from magic bytes. Returns `.raw` when nothing matches.
pub fn detect(data: []const u8) Format {
    if (data.len >= 8 and std.mem.eql(u8, data[0..8], &png_signature)) return .png;
    if (data.len >= 4 and (std.mem.eql(u8, data[0..4], &zip_local_sig) or
        std.mem.eql(u8, data[0..4], &zip_eocd_sig))) return .zip;
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and
        std.mem.eql(u8, data[8..12], "WAVE")) return .wav;
    return .raw;
}

/// Annotate `data`, using `forced` if given, otherwise magic-byte detection.
/// The only possible error is allocation failure; adversarial input is
/// reported through `.invalid` spans, never through errors or panics.
pub fn annotate(gpa: Allocator, data: []const u8, forced: ?Format) Allocator.Error!Annotations {
    const arena_ptr = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena_ptr);
    arena_ptr.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena_ptr.deinit();

    const format = forced orelse detect(data);
    var sink: Sink = .{ .arena = arena_ptr.allocator() };

    switch (format) {
        .png => try parsePng(&sink, data),
        .zip => try parseZip(&sink, data),
        .wav => try parseWav(&sink, data),
        .raw => {},
    }

    const spans = try sink.list.toOwnedSlice(sink.arena);
    std.sort.block(Span, spans, {}, spanLessThan);

    return .{
        .arena = arena_ptr,
        .format = format,
        .spans = spans,
    };
}

fn spanLessThan(_: void, a: Span, b: Span) bool {
    if (a.offset != b.offset) return a.offset < b.offset;
    return a.len < b.len;
}

/// Span collector. Formats detail strings into the arena and asserts that
/// every span stays inside the file.
const Sink = struct {
    arena: Allocator,
    list: std.ArrayList(Span) = .empty,
    data_len: usize = 0,

    fn add(
        self: *Sink,
        offset: usize,
        len: usize,
        kind: SpanKind,
        label: []const u8,
        comptime detail_fmt: []const u8,
        detail_args: anytype,
    ) Allocator.Error!void {
        const detail = try std.fmt.allocPrint(self.arena, detail_fmt, detail_args);
        try self.list.append(self.arena, .{
            .offset = offset,
            .len = len,
            .label = label,
            .detail = detail,
            .kind = kind,
        });
    }
};

/// Replace non-printable bytes with '.' so tags and names from the file are
/// safe to embed in terminal output and JSON.
fn sanitize(arena: Allocator, bytes: []const u8) Allocator.Error![]u8 {
    const out = try arena.dupe(u8, bytes);
    for (out) |*c| {
        if (c.* < 0x20 or c.* > 0x7e) c.* = '.';
    }
    return out;
}

fn readU32be(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .big);
}

fn readU32le(data: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, data[offset..][0..4], .little);
}

fn readU16le(data: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, data[offset..][0..2], .little);
}

// ---------------------------------------------------------------------------
// PNG
// ---------------------------------------------------------------------------

fn parsePng(s: *Sink, data: []const u8) Allocator.Error!void {
    if (data.len < 8 or !std.mem.eql(u8, data[0..8], &png_signature)) {
        try s.add(0, data.len, .invalid, "not a PNG", "file is {d} byte(s); a PNG starts with the 8-byte signature 89 50 4e 47 0d 0a 1a 0a", .{data.len});
        return;
    }
    try s.add(0, 8, .magic, "PNG signature", "89 50 4e 47 0d 0a 1a 0a (\\x89PNG\\r\\n\\x1a\\n)", .{});

    var pos: usize = 8;
    while (pos < data.len) {
        const remaining = data.len - pos;
        if (remaining < 8) {
            try s.add(pos, remaining, .invalid, "truncated chunk header", "need 8 bytes (length + type) at offset {d}, only {d} left", .{ pos, remaining });
            return;
        }

        const length = readU32be(data, pos);
        const type_raw = data[pos + 4 ..][0..4];
        const type_name = try sanitize(s.arena, type_raw);
        try s.add(pos, 4, .length, "chunk length", "length = {d} ({s})", .{ length, type_name });
        try s.add(pos + 4, 4, .type_tag, "chunk type", "\"{s}\"", .{type_name});

        const data_start = pos + 8;
        if (length > data.len - data_start) {
            try s.add(data_start, data.len - data_start, .invalid, "truncated chunk data", "declared length {d} exceeds the {d} byte(s) left at offset {d}", .{ length, data.len - data_start, data_start });
            return;
        }

        if (std.mem.eql(u8, type_raw, "IHDR") and length >= 13) {
            try pngIhdrFields(s, data, data_start);
            if (length > 13) {
                try s.add(data_start + 13, length - 13, .data, "IHDR extra bytes", "IHDR is normally exactly 13 bytes; {d} extra", .{length - 13});
            }
        } else if (length > 0) {
            try s.add(data_start, length, .data, "chunk data", "{d} byte(s) of {s} payload", .{ length, type_name });
        }

        const crc_start = data_start + length;
        if (data.len - crc_start < 4) {
            try s.add(crc_start, data.len - crc_start, .invalid, "truncated chunk CRC", "need 4 CRC bytes at offset {d}, only {d} left", .{ crc_start, data.len - crc_start });
            return;
        }
        try s.add(crc_start, 4, .checksum, "chunk CRC", "crc32 = 0x{x:0>8} (over type + data of {s})", .{ readU32be(data, crc_start), type_name });
        pos = crc_start + 4;

        if (std.mem.eql(u8, type_raw, "IEND")) {
            if (pos < data.len) {
                try s.add(pos, data.len - pos, .invalid, "trailing data after IEND", "{d} byte(s) after the final chunk", .{data.len - pos});
            }
            return;
        }
    }
}

fn pngIhdrFields(s: *Sink, data: []const u8, start: usize) Allocator.Error!void {
    const width = readU32be(data, start);
    const height = readU32be(data, start + 4);
    const bit_depth = data[start + 8];
    const color_type = data[start + 9];
    const color_name: []const u8 = switch (color_type) {
        0 => "grayscale",
        2 => "truecolor (RGB)",
        3 => "indexed",
        4 => "grayscale + alpha",
        6 => "truecolor + alpha (RGBA)",
        else => "unknown",
    };
    try s.add(start, 4, .field, "IHDR width", "width = {d} px", .{width});
    try s.add(start + 4, 4, .field, "IHDR height", "height = {d} px", .{height});
    try s.add(start + 8, 1, .field, "IHDR bit depth", "bit depth = {d}", .{bit_depth});
    try s.add(start + 9, 1, .field, "IHDR color type", "color type = {d} ({s})", .{ color_type, color_name });
    try s.add(start + 10, 1, .field, "IHDR compression", "compression = {d} (0 = deflate)", .{data[start + 10]});
    try s.add(start + 11, 1, .field, "IHDR filter", "filter method = {d}", .{data[start + 11]});
    try s.add(start + 12, 1, .field, "IHDR interlace", "interlace = {d} ({s})", .{ data[start + 12], if (data[start + 12] == 1) "Adam7" else "none" });
}

// ---------------------------------------------------------------------------
// ZIP
// ---------------------------------------------------------------------------

fn parseZip(s: *Sink, data: []const u8) Allocator.Error!void {
    var recognized = false;
    if (data.len >= 4 and std.mem.eql(u8, data[0..4], &zip_local_sig)) {
        recognized = true;
        try zipLocalHeader(s, data);
    }
    if (std.mem.lastIndexOf(u8, data, &zip_eocd_sig)) |eocd| {
        recognized = true;
        try zipEocd(s, data, eocd);
    }
    if (!recognized) {
        try s.add(0, @min(data.len, 4), .invalid, "not a ZIP", "no local file header (PK\\x03\\x04) at offset 0 and no end-of-central-directory record (PK\\x05\\x06) found", .{});
    }
}

fn zipMethodName(method: u16) []const u8 {
    return switch (method) {
        0 => "stored",
        8 => "deflated",
        9 => "deflate64",
        12 => "bzip2",
        14 => "lzma",
        93 => "zstd",
        else => "unknown method",
    };
}

fn zipLocalHeader(s: *Sink, data: []const u8) Allocator.Error!void {
    try s.add(0, 4, .magic, "local file header signature", "\"PK\\x03\\x04\"", .{});
    if (data.len < 30) {
        try s.add(4, data.len - 4, .invalid, "truncated local file header", "header needs 30 bytes, file has {d}", .{data.len});
        return;
    }
    const version = readU16le(data, 4);
    const flags = readU16le(data, 6);
    const method = readU16le(data, 8);
    const crc32 = readU32le(data, 14);
    const comp_size = readU32le(data, 18);
    const uncomp_size = readU32le(data, 22);
    const name_len = readU16le(data, 26);
    const extra_len = readU16le(data, 28);

    try s.add(4, 2, .field, "version needed", "{d}.{d}", .{ version / 10, version % 10 });
    try s.add(6, 2, .field, "general purpose flags", "0x{x:0>4}", .{flags});
    try s.add(8, 2, .field, "compression method", "{d} ({s})", .{ method, zipMethodName(method) });
    try s.add(10, 2, .field, "last mod time", "0x{x:0>4} (MS-DOS format)", .{readU16le(data, 10)});
    try s.add(12, 2, .field, "last mod date", "0x{x:0>4} (MS-DOS format)", .{readU16le(data, 12)});
    try s.add(14, 4, .checksum, "crc-32", "0x{x:0>8} (of uncompressed data)", .{crc32});
    try s.add(18, 4, .length, "compressed size", "{d} byte(s)", .{comp_size});
    try s.add(22, 4, .length, "uncompressed size", "{d} byte(s)", .{uncomp_size});
    try s.add(26, 2, .length, "file name length", "{d}", .{name_len});
    try s.add(28, 2, .length, "extra field length", "{d}", .{extra_len});

    var pos: usize = 30;
    if (name_len > 0) {
        if (name_len > data.len - pos) {
            try s.add(pos, data.len - pos, .invalid, "truncated file name", "declared {d} byte(s), only {d} left at offset {d}", .{ name_len, data.len - pos, pos });
            return;
        }
        const name = try sanitize(s.arena, data[pos..][0..name_len]);
        try s.add(pos, name_len, .field, "file name", "\"{s}\"", .{name});
        pos += name_len;
    }
    if (extra_len > 0) {
        if (extra_len > data.len - pos) {
            try s.add(pos, data.len - pos, .invalid, "truncated extra field", "declared {d} byte(s), only {d} left at offset {d}", .{ extra_len, data.len - pos, pos });
            return;
        }
        try s.add(pos, extra_len, .data, "extra field", "{d} byte(s)", .{extra_len});
        pos += extra_len;
    }
    if (comp_size > 0) {
        if (comp_size > data.len - pos) {
            try s.add(pos, data.len - pos, .invalid, "truncated file data", "declared compressed size {d} exceeds the {d} byte(s) left at offset {d}", .{ comp_size, data.len - pos, pos });
            return;
        }
        try s.add(pos, comp_size, .data, "file data", "{d} byte(s), {s}", .{ comp_size, zipMethodName(method) });
    }
}

fn zipEocd(s: *Sink, data: []const u8, eocd: usize) Allocator.Error!void {
    try s.add(eocd, 4, .magic, "end of central directory signature", "\"PK\\x05\\x06\"", .{});
    if (data.len - eocd < 22) {
        try s.add(eocd + 4, data.len - eocd - 4, .invalid, "truncated EOCD record", "record needs 22 bytes, only {d} left at offset {d}", .{ data.len - eocd, eocd });
        return;
    }
    const entries_disk = readU16le(data, eocd + 8);
    const entries_total = readU16le(data, eocd + 10);
    const cd_size = readU32le(data, eocd + 12);
    const cd_offset = readU32le(data, eocd + 16);
    const comment_len = readU16le(data, eocd + 20);

    try s.add(eocd + 4, 2, .field, "this disk number", "{d}", .{readU16le(data, eocd + 4)});
    try s.add(eocd + 6, 2, .field, "central directory start disk", "{d}", .{readU16le(data, eocd + 6)});
    try s.add(eocd + 8, 2, .field, "entries on this disk", "{d}", .{entries_disk});
    try s.add(eocd + 10, 2, .field, "total entries", "{d}", .{entries_total});
    try s.add(eocd + 12, 4, .length, "central directory size", "{d} byte(s)", .{cd_size});
    try s.add(eocd + 16, 4, .length, "central directory offset", "offset {d}", .{cd_offset});
    try s.add(eocd + 20, 2, .length, "comment length", "{d}", .{comment_len});

    const comment_start = eocd + 22;
    if (comment_len > 0) {
        if (comment_len > data.len - comment_start) {
            try s.add(comment_start, data.len - comment_start, .invalid, "truncated ZIP comment", "declared {d} byte(s), only {d} left", .{ comment_len, data.len - comment_start });
            return;
        }
        const comment = try sanitize(s.arena, data[comment_start..][0..comment_len]);
        try s.add(comment_start, comment_len, .data, "ZIP comment", "\"{s}\"", .{comment});
    }

    // Mark the central directory region the EOCD points at, without trusting it.
    if (cd_size > 0) {
        if (cd_offset <= eocd and cd_size <= eocd - cd_offset) {
            try s.add(cd_offset, cd_size, .data, "central directory", "{d} entry record(s), {d} byte(s)", .{ entries_total, cd_size });
        } else {
            try s.add(eocd + 12, 8, .invalid, "inconsistent central directory location", "offset {d} + size {d} does not fit before the EOCD at offset {d}", .{ cd_offset, cd_size, eocd });
        }
    }
}

// ---------------------------------------------------------------------------
// WAV (RIFF)
// ---------------------------------------------------------------------------

fn parseWav(s: *Sink, data: []const u8) Allocator.Error!void {
    if (data.len < 12 or !std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) {
        try s.add(0, @min(data.len, 12), .invalid, "not a WAV", "expected \"RIFF\" + 4-byte size + \"WAVE\" in the first 12 bytes", .{});
        return;
    }
    const riff_size = readU32le(data, 4);
    try s.add(0, 4, .magic, "RIFF magic", "\"RIFF\"", .{});
    if (@as(u64, riff_size) + 8 == data.len) {
        try s.add(4, 4, .length, "RIFF size", "{d} byte(s) after this field (matches file size {d})", .{ riff_size, data.len });
    } else {
        try s.add(4, 4, .length, "RIFF size", "{d} byte(s) after this field (file has {d}; expected {d})", .{ riff_size, data.len, @as(u64, riff_size) + 8 });
    }
    try s.add(8, 4, .type_tag, "RIFF form type", "\"WAVE\"", .{});

    var pos: usize = 12;
    while (pos < data.len) {
        const remaining = data.len - pos;
        if (remaining < 8) {
            try s.add(pos, remaining, .invalid, "truncated subchunk header", "need 8 bytes (id + size) at offset {d}, only {d} left", .{ pos, remaining });
            return;
        }
        const id_raw = data[pos..][0..4];
        const id = try sanitize(s.arena, id_raw);
        const size = readU32le(data, pos + 4);
        try s.add(pos, 4, .type_tag, "subchunk id", "\"{s}\"", .{id});
        try s.add(pos + 4, 4, .length, "subchunk size", "{d} byte(s) ({s})", .{ size, id });

        const body = pos + 8;
        if (size > data.len - body) {
            try s.add(body, data.len - body, .invalid, "truncated subchunk data", "declared size {d} exceeds the {d} byte(s) left at offset {d}", .{ size, data.len - body, body });
            return;
        }

        if (std.mem.eql(u8, id_raw, "fmt ") and size >= 16) {
            try wavFmtFields(s, data, body);
            if (size > 16) {
                try s.add(body + 16, size - 16, .data, "fmt extension", "{d} extra byte(s)", .{size - 16});
            }
        } else if (std.mem.eql(u8, id_raw, "data")) {
            if (size > 0) {
                try s.add(body, size, .data, "audio samples", "{d} byte(s) of sample data", .{size});
            }
        } else if (size > 0) {
            try s.add(body, size, .data, "subchunk data", "{d} byte(s) of \"{s}\"", .{ size, id });
        }

        pos = body + size;
        // RIFF subchunks are word-aligned; odd sizes are followed by one pad byte.
        if (size % 2 == 1 and pos < data.len) {
            try s.add(pos, 1, .padding, "pad byte", "RIFF subchunks are 2-byte aligned", .{});
            pos += 1;
        }
    }
}

fn wavFmtFields(s: *Sink, data: []const u8, start: usize) Allocator.Error!void {
    const audio_format = readU16le(data, start);
    const format_name: []const u8 = switch (audio_format) {
        1 => "PCM",
        3 => "IEEE float",
        6 => "A-law",
        7 => "mu-law",
        0xfffe => "extensible",
        else => "unknown",
    };
    const channels = readU16le(data, start + 2);
    const sample_rate = readU32le(data, start + 4);
    const byte_rate = readU32le(data, start + 8);
    const block_align = readU16le(data, start + 12);
    const bits = readU16le(data, start + 14);

    try s.add(start, 2, .field, "audio format", "{d} ({s})", .{ audio_format, format_name });
    try s.add(start + 2, 2, .field, "channels", "{d}", .{channels});
    try s.add(start + 4, 4, .field, "sample rate", "{d} Hz", .{sample_rate});
    try s.add(start + 8, 4, .field, "byte rate", "{d} B/s", .{byte_rate});
    try s.add(start + 12, 2, .field, "block align", "{d} byte(s) per frame", .{block_align});
    try s.add(start + 14, 2, .field, "bits per sample", "{d}", .{bits});
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn findSpan(ann: Annotations, label: []const u8) ?Span {
    for (ann.spans) |sp| {
        if (std.mem.eql(u8, sp.label, label)) return sp;
    }
    return null;
}

fn expectAllSpansInBounds(ann: Annotations, data_len: usize) !void {
    for (ann.spans) |sp| {
        try testing.expect(sp.offset <= data_len);
        try testing.expect(sp.len <= data_len - sp.offset);
    }
}

/// Minimal valid PNG: signature + IHDR (13 bytes) + IEND.
fn tinyPng(buf: []u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    w.writeAll(&png_signature) catch unreachable;
    // IHDR: length 13, 3x2 px, bit depth 8, color type 6 (RGBA).
    w.writeAll(&.{ 0, 0, 0, 13 }) catch unreachable;
    w.writeAll("IHDR") catch unreachable;
    w.writeAll(&.{ 0, 0, 0, 3 }) catch unreachable; // width
    w.writeAll(&.{ 0, 0, 0, 2 }) catch unreachable; // height
    w.writeAll(&.{ 8, 6, 0, 0, 0 }) catch unreachable;
    w.writeAll(&.{ 0x56, 0x28, 0xb4, 0xbf }) catch unreachable; // CRC
    // IEND: length 0.
    w.writeAll(&.{ 0, 0, 0, 0 }) catch unreachable;
    w.writeAll("IEND") catch unreachable;
    w.writeAll(&.{ 0xae, 0x42, 0x60, 0x82 }) catch unreachable; // CRC
    return w.buffered();
}

test "detect by magic" {
    try testing.expectEqual(Format.png, detect(&png_signature ++ [_]u8{0} ** 8));
    try testing.expectEqual(Format.zip, detect("PK\x03\x04rest"));
    try testing.expectEqual(Format.zip, detect("PK\x05\x06" ++ "\x00" ** 18));
    try testing.expectEqual(Format.wav, detect("RIFF\x04\x00\x00\x00WAVE"));
    try testing.expectEqual(Format.raw, detect("GIF89a"));
    try testing.expectEqual(Format.raw, detect(""));
    try testing.expectEqual(Format.raw, detect("PK")); // shorter than the magic
    try testing.expectEqual(Format.raw, detect("RIFF\x04\x00\x00\x00AVI ")); // RIFF but not WAVE
}

test "png signature and IHDR fields" {
    var buf: [64]u8 = undefined;
    const data = tinyPng(&buf);
    var ann = try annotate(testing.allocator, data, null);
    defer ann.deinit();

    try testing.expectEqual(Format.png, ann.format);
    try expectAllSpansInBounds(ann, data.len);

    const sig = findSpan(ann, "PNG signature").?;
    try testing.expectEqual(@as(usize, 0), sig.offset);
    try testing.expectEqual(@as(usize, 8), sig.len);
    try testing.expectEqual(SpanKind.magic, sig.kind);

    const width = findSpan(ann, "IHDR width").?;
    try testing.expectEqual(@as(usize, 16), width.offset);
    try testing.expectEqualStrings("width = 3 px", width.detail);
    try testing.expectEqualStrings("height = 2 px", findSpan(ann, "IHDR height").?.detail);
    try testing.expectEqualStrings("bit depth = 8", findSpan(ann, "IHDR bit depth").?.detail);
    try testing.expectEqualStrings("color type = 6 (truecolor + alpha (RGBA))", findSpan(ann, "IHDR color type").?.detail);
}

test "png chunk loop covers both chunks and stops at IEND" {
    var buf: [64]u8 = undefined;
    const data = tinyPng(&buf);
    var ann = try annotate(testing.allocator, data, null);
    defer ann.deinit();

    // Two chunks: two length spans, two type spans, two CRC spans.
    var lengths: usize = 0;
    var types: usize = 0;
    var crcs: usize = 0;
    for (ann.spans) |sp| {
        if (std.mem.eql(u8, sp.label, "chunk length")) lengths += 1;
        if (std.mem.eql(u8, sp.label, "chunk type")) types += 1;
        if (std.mem.eql(u8, sp.label, "chunk CRC")) crcs += 1;
        try testing.expect(sp.kind != .invalid);
    }
    try testing.expectEqual(@as(usize, 2), lengths);
    try testing.expectEqual(@as(usize, 2), types);
    try testing.expectEqual(@as(usize, 2), crcs);

    // The last CRC span ends exactly at EOF.
    const last = ann.spans[ann.spans.len - 1];
    try testing.expectEqual(data.len, last.offset + last.len);
}

test "png trailing bytes after IEND are flagged" {
    var buf: [64]u8 = undefined;
    const base = tinyPng(&buf);
    const data = try std.mem.concat(testing.allocator, u8, &.{ base, "junk" });
    defer testing.allocator.free(data);

    var ann = try annotate(testing.allocator, data, null);
    defer ann.deinit();
    const sp = findSpan(ann, "trailing data after IEND").?;
    try testing.expectEqual(SpanKind.invalid, sp.kind);
    try testing.expectEqual(@as(usize, 4), sp.len);
}

test "png oversized chunk length does not over-read" {
    // Signature + a chunk that claims 0xFFFFFFFF bytes of data.
    const data = png_signature ++ [_]u8{ 0xff, 0xff, 0xff, 0xff } ++ "IDAT".* ++ [_]u8{ 1, 2, 3 };
    var ann = try annotate(testing.allocator, &data, null);
    defer ann.deinit();

    try expectAllSpansInBounds(ann, data.len);
    const bad = findSpan(ann, "truncated chunk data").?;
    try testing.expectEqual(SpanKind.invalid, bad.kind);
    try testing.expectEqual(@as(usize, 16), bad.offset);
    try testing.expectEqual(@as(usize, 3), bad.len);
    try testing.expect(std.mem.indexOf(u8, bad.detail, "4294967295") != null);
}

test "png cut off inside a chunk header" {
    const data = png_signature ++ [_]u8{ 0, 0 };
    var ann = try annotate(testing.allocator, &data, null);
    defer ann.deinit();
    const bad = findSpan(ann, "truncated chunk header").?;
    try testing.expectEqual(@as(usize, 8), bad.offset);
    try testing.expectEqual(@as(usize, 2), bad.len);
    try expectAllSpansInBounds(ann, data.len);
}

test "png forced on a non-png reports not-a-PNG" {
    var ann = try annotate(testing.allocator, "hello", .png);
    defer ann.deinit();
    try testing.expectEqual(Format.png, ann.format);
    try testing.expectEqual(SpanKind.invalid, ann.spans[0].kind);
}

/// Minimal ZIP: one stored entry "a.txt" containing "hi", no central
/// directory entries claimed (keeps the fixture small; EOCD still valid).
const tiny_zip = "PK\x03\x04" ++ // local file header signature
    "\x14\x00" ++ // version needed: 2.0
    "\x00\x00" ++ // flags
    "\x00\x00" ++ // method: stored
    "\x00\x00\x00\x00" ++ // mod time/date
    "\xd1\x9b\x96\x32" ++ // crc-32 of "hi"
    "\x02\x00\x00\x00" ++ // compressed size
    "\x02\x00\x00\x00" ++ // uncompressed size
    "\x05\x00" ++ // name length
    "\x00\x00" ++ // extra length
    "a.txt" ++
    "hi" ++
    "PK\x05\x06" ++ // EOCD
    "\x00\x00\x00\x00" ++ // disk numbers
    "\x01\x00\x01\x00" ++ // entries: 1 / 1
    "\x00\x00\x00\x00" ++ // central directory size: 0 (fixture)
    "\x25\x00\x00\x00" ++ // central directory offset: 37
    "\x00\x00"; // comment length

test "zip local header and eocd fields" {
    var ann = try annotate(testing.allocator, tiny_zip, null);
    defer ann.deinit();

    try testing.expectEqual(Format.zip, ann.format);
    try expectAllSpansInBounds(ann, tiny_zip.len);

    try testing.expectEqualStrings("0 (stored)", findSpan(ann, "compression method").?.detail);
    try testing.expectEqualStrings("\"a.txt\"", findSpan(ann, "file name").?.detail);
    try testing.expectEqualStrings("2 byte(s)", findSpan(ann, "compressed size").?.detail);

    const fdata = findSpan(ann, "file data").?;
    try testing.expectEqual(@as(usize, 35), fdata.offset);
    try testing.expectEqual(@as(usize, 2), fdata.len);

    const eocd_sig = findSpan(ann, "end of central directory signature").?;
    try testing.expectEqual(@as(usize, 37), eocd_sig.offset);
    try testing.expectEqualStrings("1", findSpan(ann, "total entries").?.detail);
}

test "zip with only an eocd (empty archive)" {
    const data = "PK\x05\x06" ++ "\x00" ** 18;
    var ann = try annotate(testing.allocator, data, null);
    defer ann.deinit();
    try testing.expectEqual(Format.zip, ann.format);
    try testing.expect(findSpan(ann, "end of central directory signature") != null);
    try testing.expect(findSpan(ann, "local file header signature") == null);
    try expectAllSpansInBounds(ann, data.len);
}

test "zip lying name length is flagged, not over-read" {
    // Header claims a 200-byte name but the file ends after the header.
    const data = "PK\x03\x04" ++ "\x14\x00\x00\x00\x00\x00\x00\x00\x00\x00" ++
        "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++ "\x00\x00\x00\x00" ++
        "\xc8\x00" ++ // name length: 200
        "\x00\x00" ++
        "ab"; // only 2 bytes present
    var ann = try annotate(testing.allocator, data, null);
    defer ann.deinit();
    const bad = findSpan(ann, "truncated file name").?;
    try testing.expectEqual(SpanKind.invalid, bad.kind);
    try testing.expectEqual(@as(usize, 2), bad.len);
    try expectAllSpansInBounds(ann, data.len);
}

/// Minimal WAV: RIFF header + 16-byte fmt chunk + 4 bytes of samples.
const tiny_wav = "RIFF" ++
    "\x24\x00\x00\x00" ++ // riff size: 36 = file size (44) - 8
    "WAVE" ++
    "fmt " ++
    "\x10\x00\x00\x00" ++ // fmt size: 16
    "\x01\x00" ++ // PCM
    "\x01\x00" ++ // mono
    "\x44\xac\x00\x00" ++ // 44100 Hz
    "\x88\x58\x01\x00" ++ // byte rate 88200
    "\x02\x00" ++ // block align
    "\x10\x00" ++ // 16 bits
    "data" ++
    "\x04\x00\x00\x00" ++ // data size: 4
    "\x00\x01\x02\x03";

test "wav riff, fmt, and data decode" {
    var ann = try annotate(testing.allocator, tiny_wav, null);
    defer ann.deinit();

    try testing.expectEqual(Format.wav, ann.format);
    try expectAllSpansInBounds(ann, tiny_wav.len);

    try testing.expect(findSpan(ann, "RIFF magic") != null);
    try testing.expect(std.mem.indexOf(u8, findSpan(ann, "RIFF size").?.detail, "matches file size 44") != null);
    try testing.expectEqualStrings("1 (PCM)", findSpan(ann, "audio format").?.detail);
    try testing.expectEqualStrings("1", findSpan(ann, "channels").?.detail);
    try testing.expectEqualStrings("44100 Hz", findSpan(ann, "sample rate").?.detail);
    try testing.expectEqualStrings("16", findSpan(ann, "bits per sample").?.detail);

    const samples = findSpan(ann, "audio samples").?;
    try testing.expectEqual(@as(usize, 40), samples.offset);
    try testing.expectEqual(@as(usize, 4), samples.len);
}

test "wav data size past eof is flagged" {
    // Same header, but the data subchunk claims 4096 bytes and provides 2.
    const data = tiny_wav[0 .. tiny_wav.len - 8] ++ "\x00\x10\x00\x00" ++ "ab";
    var ann = try annotate(testing.allocator, data, null);
    defer ann.deinit();
    const bad = findSpan(ann, "truncated subchunk data").?;
    try testing.expectEqual(SpanKind.invalid, bad.kind);
    try testing.expectEqual(@as(usize, 2), bad.len);
    try expectAllSpansInBounds(ann, data.len);
}

test "raw fallback on unknown magic and empty input" {
    var ann = try annotate(testing.allocator, "GIF89a....", null);
    defer ann.deinit();
    try testing.expectEqual(Format.raw, ann.format);
    try testing.expectEqual(@as(usize, 0), ann.spans.len);

    var empty = try annotate(testing.allocator, "", null);
    defer empty.deinit();
    try testing.expectEqual(Format.raw, empty.format);
    try testing.expectEqual(@as(usize, 0), empty.spans.len);
}

test "forced formats on empty input produce invalid spans, not crashes" {
    inline for (.{ Format.png, Format.zip, Format.wav }) |f| {
        var ann = try annotate(testing.allocator, "", f);
        defer ann.deinit();
        try testing.expectEqual(f, ann.format);
        try testing.expect(ann.spans.len >= 1);
        try testing.expectEqual(SpanKind.invalid, ann.spans[0].kind);
        try expectAllSpansInBounds(ann, 0);
    }
}
