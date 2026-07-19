//! PNG (Portable Network Graphics) annotator.
//!
//! A PNG file is an 8-byte signature followed by a sequence of chunks.
//! Every chunk has the same shape:
//!
//!     4 bytes  length of the data field (big-endian)
//!     4 bytes  chunk type (four ASCII letters, e.g. "IHDR")
//!     n bytes  data
//!     4 bytes  CRC-32 over type + data
//!
//! The stream must start with IHDR and end with IEND. This parser decodes
//! the fields of the common chunks and verifies every CRC.

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "png",
    .name = "PNG image",
    .description = "8-byte signature, then chunks: [length u32be][type 4cc][data][crc32]",
    .detect = detect,
    .parse = parse,
};

const signature = [8]u8{ 0x89, 'P', 'N', 'G', '\r', '\n', 0x1a, '\n' };

fn detect(bytes: []const u8) bool {
    return bytes.len >= 8 and std.mem.eql(u8, bytes[0..8], &signature);
}

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (!detect(bytes)) {
        try sink.add(0, @min(bytes.len, 8), .warning, "PNG signature missing or damaged (expected 89 50 4e 47 0d 0a 1a 0a)");
        if (bytes.len <= 8) return;
    } else {
        try sink.add(0, 8, .magic, "PNG signature: \\x89 'PNG' \\r \\n \\x1a \\n (detects 7-bit and newline corruption)");
    }

    var pos: usize = 8;
    while (pos < bytes.len) {
        if (bytes.len - pos < 8) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: not enough bytes for a chunk header");
            return;
        }
        const data_len = std.mem.readInt(u32, bytes[pos..][0..4], .big);
        const chunk_type = bytes[pos + 4 ..][0..4];
        const tag = try core.asciiTag(sink.arena, chunk_type);

        try sink.addf(pos, 4, .size, "chunk length = {d} (bytes of data, big-endian)", .{data_len});

        // Chunk-type case bits carry meaning: lowercase 1st letter means the
        // chunk is ancillary (safe for decoders to skip).
        const ancillary = chunk_type[0] & 0x20 != 0;
        try sink.addf(pos + 4, 4, .type_tag, "chunk type \"{s}\" -- {s}{s}", .{
            tag,
            describeType(chunk_type),
            if (ancillary) " [ancillary]" else " [critical]",
        });

        const data_start = pos + 8;
        if (bytes.len - data_start < data_len) {
            try sink.add(data_start, bytes.len - data_start, .warning, "truncated: chunk data runs past end of file");
            return;
        }
        const data = bytes[data_start .. data_start + data_len];
        try annotateData(chunk_type, data, data_start, sink);

        const crc_off = data_start + data_len;
        if (bytes.len - crc_off < 4) {
            try sink.add(crc_off, bytes.len - crc_off, .warning, "truncated: missing CRC");
            return;
        }
        const stored_crc = std.mem.readInt(u32, bytes[crc_off..][0..4], .big);
        const computed = std.hash.Crc32.hash(bytes[pos + 4 .. crc_off]);
        if (stored_crc == computed) {
            try sink.addf(crc_off, 4, .checksum, "CRC-32 of type+data = 0x{x:0>8} (valid)", .{stored_crc});
        } else {
            try sink.addf(crc_off, 4, .warning, "CRC-32 = 0x{x:0>8} but computed 0x{x:0>8} (MISMATCH!)", .{ stored_crc, computed });
        }

        pos = crc_off + 4;
        if (std.mem.eql(u8, chunk_type, "IEND")) {
            if (pos < bytes.len) {
                try sink.add(pos, bytes.len - pos, .warning, "bytes after IEND (PNG viewers ignore these; a classic hiding spot)");
            }
            return;
        }
    }
    try sink.add(bytes.len, 0, .warning, "file ended without an IEND chunk");
}

fn describeType(t: *const [4]u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "IHDR", "image header, always the first chunk" },
        .{ "PLTE", "palette: list of RGB triples" },
        .{ "IDAT", "image data (zlib/deflate compressed scanlines)" },
        .{ "IEND", "end of image, always the last chunk" },
        .{ "tEXt", "uncompressed text metadata (keyword\\0value)" },
        .{ "zTXt", "compressed text metadata" },
        .{ "iTXt", "international (UTF-8) text metadata" },
        .{ "tIME", "last-modification time" },
        .{ "gAMA", "image gamma" },
        .{ "cHRM", "chromaticity coordinates" },
        .{ "sRGB", "sRGB rendering intent" },
        .{ "iCCP", "embedded ICC color profile" },
        .{ "pHYs", "physical pixel dimensions (DPI)" },
        .{ "bKGD", "default background color" },
        .{ "tRNS", "transparency info for palette/opaque images" },
        .{ "sBIT", "significant bits per channel" },
        .{ "acTL", "APNG: animation control" },
        .{ "fcTL", "APNG: frame control" },
        .{ "fdAT", "APNG: frame data" },
    });
    return map.get(t) orelse "unrecognized chunk type";
}

fn annotateData(chunk_type: *const [4]u8, data: []const u8, off: usize, sink: *Sink) !void {
    if (data.len == 0) return;

    if (std.mem.eql(u8, chunk_type, "IHDR") and data.len >= 13) {
        const width = std.mem.readInt(u32, data[0..4], .big);
        const height = std.mem.readInt(u32, data[4..8], .big);
        try sink.addfDepth(off, 4, .field, 1, "width = {d} px", .{width});
        try sink.addfDepth(off + 4, 4, .field, 1, "height = {d} px", .{height});
        try sink.addfDepth(off + 8, 1, .field, 1, "bit depth = {d} bits per sample", .{data[8]});
        try sink.addfDepth(off + 9, 1, .field, 1, "color type = {d} ({s})", .{ data[9], colorTypeName(data[9]) });
        try sink.addfDepth(off + 10, 1, .field, 1, "compression = {d} ({s})", .{ data[10], if (data[10] == 0) "deflate, the only defined method" else "invalid!" });
        try sink.addfDepth(off + 11, 1, .field, 1, "filter method = {d} ({s})", .{ data[11], if (data[11] == 0) "adaptive per-scanline filtering" else "invalid!" });
        try sink.addfDepth(off + 12, 1, .field, 1, "interlace = {d} ({s})", .{ data[12], if (data[12] == 1) "Adam7 interlaced" else "no interlacing" });
        return;
    }
    if (std.mem.eql(u8, chunk_type, "pHYs") and data.len >= 9) {
        const x = std.mem.readInt(u32, data[0..4], .big);
        const y = std.mem.readInt(u32, data[4..8], .big);
        const unit = data[8];
        try sink.addfDepth(off, 4, .field, 1, "pixels per unit, X = {d}", .{x});
        try sink.addfDepth(off + 4, 4, .field, 1, "pixels per unit, Y = {d}", .{y});
        if (unit == 1) {
            // 1 inch = 0.0254 m
            const dpi = @as(f64, @floatFromInt(x)) * 0.0254;
            try sink.addfDepth(off + 8, 1, .field, 1, "unit = meter (about {d:.0} DPI)", .{dpi});
        } else {
            try sink.addDepth(off + 8, 1, .field, 1, "unit = unspecified (aspect ratio only)");
        }
        return;
    }
    if (std.mem.eql(u8, chunk_type, "gAMA") and data.len >= 4) {
        const g = std.mem.readInt(u32, data[0..4], .big);
        try sink.addfDepth(off, 4, .field, 1, "gamma x 100000 = {d} (gamma = {d:.4})", .{ g, @as(f64, @floatFromInt(g)) / 100000.0 });
        return;
    }
    if (std.mem.eql(u8, chunk_type, "sRGB") and data.len >= 1) {
        const intent: []const u8 = switch (data[0]) {
            0 => "perceptual",
            1 => "relative colorimetric",
            2 => "saturation",
            3 => "absolute colorimetric",
            else => "invalid",
        };
        try sink.addfDepth(off, 1, .field, 1, "rendering intent = {d} ({s})", .{ data[0], intent });
        return;
    }
    if (std.mem.eql(u8, chunk_type, "tIME") and data.len >= 7) {
        const year = std.mem.readInt(u16, data[0..2], .big);
        try sink.addfDepth(off, 7, .field, 1, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} UTC", .{ year, data[2], data[3], data[4], data[5], data[6] });
        return;
    }
    if (std.mem.eql(u8, chunk_type, "tEXt")) {
        if (std.mem.indexOfScalar(u8, data, 0)) |nul| {
            const key = try core.asciiTag(sink.arena, data[0..nul]);
            try sink.addfDepth(off, nul + 1, .field, 1, "keyword = \"{s}\" (NUL-terminated)", .{key});
            const rest = data.len - nul - 1;
            const preview_len = @min(rest, 40);
            const val = try core.asciiTag(sink.arena, data[nul + 1 .. nul + 1 + preview_len]);
            try sink.addfDepth(off + nul + 1, rest, .field, 1, "text = \"{s}{s}\"", .{ val, if (preview_len < rest) "..." else "" });
            return;
        }
    }
    if (std.mem.eql(u8, chunk_type, "PLTE")) {
        try sink.addfDepth(off, data.len, .data, 1, "{d} palette entries x 3 bytes (R, G, B)", .{data.len / 3});
        return;
    }
    if (std.mem.eql(u8, chunk_type, "IDAT")) {
        const note = if (data.len >= 2 and data[0] == 0x78)
            " -- starts with 0x78: a zlib stream header"
        else
            "";
        try sink.addfDepth(off, data.len, .data, 1, "compressed image data{s}", .{note});
        return;
    }
    try sink.addDepth(off, data.len, .data, 1, "chunk data");
}

fn colorTypeName(t: u8) []const u8 {
    return switch (t) {
        0 => "grayscale",
        2 => "truecolor RGB",
        3 => "indexed (palette)",
        4 => "grayscale + alpha",
        6 => "truecolor RGBA",
        else => "invalid",
    };
}
