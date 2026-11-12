//! JPEG (JFIF / Exif) annotator.
//!
//! A JPEG file is a sequence of marker segments (ITU-T T.81, Annex B):
//!
//!     FF D8                      SOI, start of image (no length)
//!     FF xx [len u16be] [data]   a segment; len counts itself, not the marker
//!     FF DA [len] [header]       SOS, then entropy-coded data up to the next
//!                                marker (FF 00 is a stuffed data byte,
//!                                FF D0..D7 are restart markers inside it)
//!     FF D9                      EOI, end of image
//!
//! All integers are big-endian. The interesting segments are the frame
//! header (SOFn: size and components), the quantization and Huffman tables,
//! and the application segments: APP0 "JFIF" and APP1 "Exif" (a TIFF file).

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "jpeg",
    .name = "JPEG image",
    .description = "marker segments [FF xx][length u16be][data]: SOI, APPn, DQT, SOFn, DHT, SOS + entropy data, EOI",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 3 and bytes[0] == 0xff and bytes[1] == 0xd8 and bytes[2] == 0xff;
}

fn markerName(m: u8) []const u8 {
    return switch (m) {
        0xd8 => "SOI -- start of image",
        0xd9 => "EOI -- end of image",
        0xc0 => "SOF0 -- frame header, baseline DCT",
        0xc1 => "SOF1 -- frame header, extended sequential DCT",
        0xc2 => "SOF2 -- frame header, progressive DCT",
        0xc3 => "SOF3 -- frame header, lossless",
        0xc5...0xc7 => "SOFn -- frame header, differential (hierarchical)",
        0xc9...0xcb, 0xcd...0xcf => "SOFn -- frame header, arithmetic coding",
        0xc4 => "DHT -- define Huffman tables",
        0xcc => "DAC -- define arithmetic coding conditioning",
        0xdb => "DQT -- define quantization tables",
        0xdd => "DRI -- define restart interval",
        0xda => "SOS -- start of scan",
        0xfe => "COM -- comment",
        0xe0 => "APP0 -- application segment (JFIF)",
        0xe1 => "APP1 -- application segment (Exif or XMP)",
        0xe2 => "APP2 -- application segment (often an ICC profile)",
        0xee => "APP14 -- application segment (Adobe)",
        0xe3...0xed, 0xef => "APPn -- application segment",
        0xd0...0xd7 => "RSTn -- restart marker",
        0x01 => "TEM -- temporary marker",
        else => "unknown marker",
    };
}

fn isSof(m: u8) bool {
    return (m >= 0xc0 and m <= 0xcf) and m != 0xc4 and m != 0xc8 and m != 0xcc;
}

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (!detect(bytes)) {
        try sink.add(0, bytes.len, .warning, "not a JPEG: expected FF D8 FF at the start");
        return;
    }
    var pos: usize = 0;
    var lossless = false;
    while (pos < bytes.len) {
        if (bytes.len - pos < 2) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: a lone byte where a marker should be");
            return;
        }
        if (bytes[pos] != 0xff) {
            try sink.addf(pos, bytes.len - pos, .warning, "expected a marker (FF) at 0x{x}; stopping", .{pos});
            return;
        }
        // Any number of FF fill bytes may precede a marker.
        var m_pos = pos + 1;
        while (m_pos < bytes.len and bytes[m_pos] == 0xff) m_pos += 1;
        if (m_pos > pos + 1) {
            try sink.add(pos, m_pos - pos - 1, .padding, "fill bytes (FF) before a marker");
            pos = m_pos - 1;
        }
        if (m_pos >= bytes.len) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: file ends inside a marker");
            return;
        }
        const m = bytes[m_pos];
        try sink.addf(pos, 2, .magic, "marker FF {x:0>2}: {s}", .{ m, markerName(m) });
        pos += 2;

        if (m == 0xd8 or m == 0x01 or (m >= 0xd0 and m <= 0xd7)) continue;
        if (m == 0xd9) {
            if (pos < bytes.len) {
                try sink.addf(pos, bytes.len - pos, .warning, "{d} bytes after EOI (ignored by decoders; can hide data)", .{bytes.len - pos});
            }
            return;
        }
        if (bytes.len - pos < 2) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: segment length missing");
            return;
        }
        const len = std.mem.readInt(u16, bytes[pos..][0..2], .big);
        if (len < 2) {
            try sink.addf(pos, 2, .warning, "segment length = {d}, but it must count its own 2 bytes", .{len});
            return;
        }
        try sink.addf(pos, 2, .size, "segment length = {d} (includes these 2 bytes)", .{len});
        const body_start = pos + 2;
        const body_len: usize = len - 2;
        if (bytes.len - body_start < body_len) {
            try sink.add(body_start, bytes.len - body_start, .warning, "truncated: segment runs past end of file");
            return;
        }
        const body = bytes[body_start .. body_start + body_len];
        if (isSof(m)) lossless = m == 0xc3 or m == 0xc7 or m == 0xcb or m == 0xcf;
        try segment(m, body, body_start, lossless, sink);
        pos = body_start + body_len;

        if (m == 0xda) pos = try entropyData(bytes, pos, sink) orelse return;
    }
    try sink.add(bytes.len, 0, .warning, "file ended without an EOI marker");
}

fn segment(m: u8, body: []const u8, off: usize, lossless: bool, sink: *Sink) !void {
    if (isSof(m) and body.len >= 6) return frameHeader(body, off, sink);
    switch (m) {
        0xdb => return quantTables(body, off, sink),
        0xc4 => return huffTables(body, off, sink),
        0xda => return scanHeader(body, off, lossless, sink),
        0xdd => if (body.len == 2) {
            const ri = std.mem.readInt(u16, body[0..2], .big);
            try sink.addfDepth(off, 2, .field, 1, "restart interval = {d} MCUs (0 = no restart markers)", .{ri});
            return;
        },
        0xfe => {
            const shown = try core.asciiTag(sink.arena, body[0..@min(body.len, 60)]);
            try sink.addfDepth(off, body.len, .field, 1, "comment: \"{s}\"", .{shown});
            return;
        },
        0xe0 => if (body.len >= 14 and std.mem.eql(u8, body[0..5], "JFIF\x00")) return jfif(body, off, sink),
        0xe1 => if (body.len >= 6 and std.mem.eql(u8, body[0..6], "Exif\x00\x00")) return exif(body, off, sink),
        else => {},
    }
    if (body.len > 0) try sink.addDepth(off, body.len, .data, 1, "segment data");
}

fn frameHeader(body: []const u8, off: usize, sink: *Sink) !void {
    const height = std.mem.readInt(u16, body[1..3], .big);
    const width = std.mem.readInt(u16, body[3..5], .big);
    const ncomp = body[5];
    try sink.addfDepth(off, 1, .field, 1, "sample precision = {d} bits", .{body[0]});
    try sink.addfDepth(off + 1, 2, .field, 1, "height = {d} px{s}", .{ height, if (height == 0) " (0: defined later by a DNL marker)" else "" });
    try sink.addfDepth(off + 3, 2, .field, 1, "width = {d} px", .{width});
    try sink.addfDepth(off + 5, 1, .field, 1, "components = {d} ({s})", .{ ncomp, switch (ncomp) {
        1 => "grayscale",
        3 => "usually YCbCr",
        4 => "usually CMYK or YCCK",
        else => "unusual",
    } });
    var p: usize = 6;
    var i: usize = 0;
    while (i < ncomp and p + 3 <= body.len) : (i += 1) {
        const hv = body[p + 1];
        try sink.addfDepth(off + p, 3, .field, 2, "component id {d}: sampling {d}x{d}, quantization table {d}", .{ body[p], hv >> 4, hv & 0x0f, body[p + 2] });
        p += 3;
    }
    if (p < body.len) try sink.addDepth(off + p, body.len - p, .warning, 2, "unexpected bytes after the component list");
}

fn quantTables(body: []const u8, off: usize, sink: *Sink) !void {
    var p: usize = 0;
    while (p < body.len) {
        const pq = body[p] >> 4;
        const tq = body[p] & 0x0f;
        const size: usize = if (pq == 0) 64 else 128;
        try sink.addfDepth(off + p, 1, .field, 1, "table {d}, {s} entries", .{ tq, if (pq == 0) "8-bit" else "16-bit" });
        if (body.len - p - 1 < size) {
            try sink.addDepth(off + p + 1, body.len - p - 1, .warning, 1, "truncated quantization table");
            return;
        }
        const first: u16 = if (pq == 0) body[p + 1] else std.mem.readInt(u16, body[p + 1 ..][0..2], .big);
        try sink.addfDepth(off + p + 1, size, .data, 2, "64 quantizers in zigzag order (DC divisor = {d}; smaller = higher quality)", .{first});
        p += 1 + size;
    }
}

fn huffTables(body: []const u8, off: usize, sink: *Sink) !void {
    var p: usize = 0;
    while (p < body.len) {
        if (body.len - p < 17) {
            try sink.addDepth(off + p, body.len - p, .warning, 1, "truncated Huffman table");
            return;
        }
        const tc = body[p] >> 4;
        const th = body[p] & 0x0f;
        try sink.addfDepth(off + p, 1, .field, 1, "table {d}, {s}", .{ th, if (tc == 0) "DC (differences of block averages)" else "AC (run/size of coefficients)" });
        var total: usize = 0;
        for (body[p + 1 .. p + 17]) |n| total += n;
        try sink.addfDepth(off + p + 1, 16, .size, 2, "code counts for lengths 1..16 bits: {d} codes in all", .{total});
        if (body.len - p - 17 < total) {
            try sink.addDepth(off + p + 17, body.len - p - 17, .warning, 2, "truncated: fewer symbols than the counts promise");
            return;
        }
        if (total > 0) try sink.addfDepth(off + p + 17, total, .data, 2, "{d} symbols, shortest code first", .{total});
        p += 17 + total;
    }
}

fn scanHeader(body: []const u8, off: usize, lossless: bool, sink: *Sink) !void {
    if (body.len < 1) return;
    const ns = body[0];
    try sink.addfDepth(off, 1, .field, 1, "components in this scan = {d}", .{ns});
    var p: usize = 1;
    var i: usize = 0;
    while (i < ns and p + 2 <= body.len) : (i += 1) {
        try sink.addfDepth(off + p, 2, .field, 2, "component id {d}: DC table {d}, AC table {d}", .{ body[p], body[p + 1] >> 4, body[p + 1] & 0x0f });
        p += 2;
    }
    if (p + 3 <= body.len) {
        if (lossless) {
            // In lossless mode Ss picks the predictor and Al is the point
            // transform; Se and Ah are zero (T.81 B.2.3).
            try sink.addfDepth(off + p, 3, .field, 2, "predictor {d}, point transform {d} (lossless scan)", .{ body[p], body[p + 2] & 0x0f });
        } else {
            try sink.addfDepth(off + p, 3, .field, 2, "spectral selection {d}..{d}, successive approximation {d}/{d}", .{ body[p], body[p + 1], body[p + 2] >> 4, body[p + 2] & 0x0f });
        }
        p += 3;
    }
    if (p < body.len) try sink.addDepth(off + p, body.len - p, .warning, 2, "unexpected bytes in the scan header");
}

/// The entropy-coded data after SOS runs to the next marker that is not a
/// stuffed FF 00 or a restart marker. Returns where that marker starts.
fn entropyData(bytes: []const u8, start: usize, sink: *Sink) !?usize {
    var p = start;
    var restarts: usize = 0;
    var stuffed: usize = 0;
    while (p + 1 < bytes.len) : (p += 1) {
        if (bytes[p] != 0xff) continue;
        const next = bytes[p + 1];
        if (next == 0x00) {
            stuffed += 1;
            p += 1;
        } else if (next >= 0xd0 and next <= 0xd7) {
            restarts += 1;
            p += 1;
        } else if (next == 0xff) {
            continue;
        } else break;
    }
    if (p + 1 >= bytes.len) {
        try sink.addfDepth(start, bytes.len - start, .warning, 1, "entropy-coded data runs to end of file without a marker ({d} bytes)", .{bytes.len - start});
        return null;
    }
    try sink.addfDepth(start, p - start, .data, 1, "entropy-coded data: {d} bytes ({d} stuffed FF 00, {d} restart markers)", .{ p - start, stuffed, restarts });
    return p;
}

fn jfif(body: []const u8, off: usize, sink: *Sink) !void {
    try sink.addDepth(off, 5, .type_tag, 1, "identifier \"JFIF\\0\"");
    try sink.addfDepth(off + 5, 2, .field, 1, "JFIF version {d}.{d:0>2}", .{ body[5], body[6] });
    const units = body[7];
    try sink.addfDepth(off + 7, 1, .field, 1, "density units = {d} ({s})", .{ units, switch (units) {
        0 => "none: just an aspect ratio",
        1 => "dots per inch",
        2 => "dots per cm",
        else => "invalid",
    } });
    try sink.addfDepth(off + 8, 2, .field, 1, "x density = {d}", .{std.mem.readInt(u16, body[8..10], .big)});
    try sink.addfDepth(off + 10, 2, .field, 1, "y density = {d}", .{std.mem.readInt(u16, body[10..12], .big)});
    const tw = body[12];
    const th = body[13];
    try sink.addfDepth(off + 12, 2, .field, 1, "thumbnail = {d}x{d} px", .{ tw, th });
    if (body.len > 14) try sink.addfDepth(off + 14, body.len - 14, .data, 1, "thumbnail RGB pixels ({d} bytes)", .{body.len - 14});
}

fn exif(body: []const u8, off: usize, sink: *Sink) !void {
    try sink.addDepth(off, 6, .type_tag, 1, "identifier \"Exif\\0\\0\" -- a TIFF file follows");
    const tiff = body[6..];
    if (tiff.len < 8) {
        try sink.addDepth(off + 6, tiff.len, .warning, 1, "truncated TIFF header");
        return;
    }
    const little = std.mem.eql(u8, tiff[0..2], "II");
    const big = std.mem.eql(u8, tiff[0..2], "MM");
    if (!little and !big) {
        try sink.addDepth(off + 6, tiff.len, .warning, 1, "bad TIFF byte order (expected II or MM)");
        return;
    }
    const endian: std.builtin.Endian = if (little) .little else .big;
    try sink.addfDepth(off + 6, 2, .field, 2, "byte order \"{s}\" ({s})", .{ tiff[0..2], if (little) "Intel, little-endian" else "Motorola, big-endian" });
    try sink.addfDepth(off + 8, 2, .magic, 2, "TIFF magic = {d}", .{std.mem.readInt(u16, tiff[2..4], endian)});
    const ifd0 = std.mem.readInt(u32, tiff[4..8], endian);
    try sink.addfDepth(off + 10, 4, .field, 2, "offset of IFD0 = {d} (from the byte-order mark)", .{ifd0});
    if (ifd0 >= 8 and ifd0 <= tiff.len and tiff.len - ifd0 >= 2) {
        const n = std.mem.readInt(u16, tiff[ifd0..][0..2], endian);
        if (ifd0 > 8) try sink.addDepth(off + 14, ifd0 - 8, .data, 2, "data before IFD0");
        try sink.addfDepth(off + 6 + ifd0, 2, .size, 2, "IFD0 entries = {d} (12 bytes each: tag, type, count, value or offset)", .{n});
        const rest = ifd0 + 2;
        if (rest < tiff.len) try sink.addfDepth(off + 6 + rest, tiff.len - rest, .data, 2, "IFD0 entries, next-IFD offset, and values ({d} bytes)", .{tiff.len - rest});
    } else if (tiff.len > 8) {
        try sink.addDepth(off + 14, tiff.len - 8, .warning, 2, "IFD0 offset points outside the Exif segment");
    }
}
