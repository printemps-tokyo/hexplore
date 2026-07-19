//! GIF (Graphics Interchange Format) annotator.
//!
//! Layout of a GIF file:
//!
//!     6 bytes  header: "GIF87a" or "GIF89a"
//!     7 bytes  Logical Screen Descriptor (canvas size + flags)
//!     [Global Color Table]           if the GCT flag is set
//!     blocks, introduced by one byte:
//!       0x21   extension  (graphic control, comment, application, ...)
//!       0x2C   image descriptor, then LZW-compressed pixel data
//!       0x3B   trailer: end of file
//!
//! Variable-length payloads are stored as *sub-blocks*: a length byte
//! (1-255) followed by that many bytes, repeated, ending with a 0x00 byte.
//! All multi-byte integers are little-endian.

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "gif",
    .name = "GIF image",
    .description = "header + logical screen descriptor + color tables + blocks (0x21 ext / 0x2c image / 0x3b trailer)",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 6 and
        (std.mem.eql(u8, bytes[0..6], "GIF87a") or std.mem.eql(u8, bytes[0..6], "GIF89a"));
}

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (bytes.len < 6) {
        try sink.add(0, bytes.len, .warning, "too short to be a GIF (needs the 6-byte signature)");
        return;
    }
    try sink.addf(0, 6, .magic, "signature \"{s}\" ({s})", .{
        bytes[0..6],
        if (bytes[4] == '9') "GIF89a: adds transparency, animation, comments" else "GIF87a: the original 1987 spec",
    });

    if (bytes.len < 13) {
        try sink.add(6, bytes.len - 6, .warning, "truncated: logical screen descriptor needs 7 bytes");
        return;
    }

    // Logical Screen Descriptor.
    const width = std.mem.readInt(u16, bytes[6..8], .little);
    const height = std.mem.readInt(u16, bytes[8..10], .little);
    const packed_flags = bytes[10];
    const has_gct = packed_flags & 0x80 != 0;
    const color_res = ((packed_flags >> 4) & 0x07) + 1;
    const gct_size = @as(usize, 2) << @intCast(packed_flags & 0x07);
    try sink.addf(6, 2, .field, "canvas width = {d} px (little-endian u16)", .{width});
    try sink.addf(8, 2, .field, "canvas height = {d} px", .{height});
    try sink.addf(10, 1, .field, "packed flags: GCT={s}, color resolution={d} bits, GCT size=2^(n+1)={d}", .{
        if (has_gct) "yes" else "no", color_res, gct_size,
    });
    try sink.addf(11, 1, .field, "background color index = {d}", .{bytes[11]});
    try sink.addf(12, 1, .field, "pixel aspect ratio = {d} ({s})", .{
        bytes[12],
        if (bytes[12] == 0) "none specified" else "(n+15)/64",
    });

    var pos: usize = 13;
    if (has_gct) {
        const table_bytes = gct_size * 3;
        if (bytes.len - pos < table_bytes) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated global color table");
            return;
        }
        try sink.addf(pos, table_bytes, .data, "Global Color Table: {d} colors x 3 bytes (R,G,B); color #0 = #{x:0>2}{x:0>2}{x:0>2}", .{
            gct_size, bytes[pos], bytes[pos + 1], bytes[pos + 2],
        });
        pos += table_bytes;
    }

    while (pos < bytes.len) {
        switch (bytes[pos]) {
            0x3b => {
                try sink.add(pos, 1, .magic, "trailer 0x3b ';' -- end of GIF stream");
                pos += 1;
                if (pos < bytes.len) {
                    try sink.add(pos, bytes.len - pos, .warning, "bytes after trailer (ignored by decoders)");
                }
                return;
            },
            0x21 => pos = try parseExtension(bytes, pos, sink),
            0x2c => pos = try parseImage(bytes, pos, sink),
            else => {
                try sink.addf(pos, bytes.len - pos, .warning, "unknown block introducer 0x{x:0>2} -- cannot continue parsing", .{bytes[pos]});
                return;
            },
        }
        if (pos == 0) return; // parse helpers signal fatal truncation with 0
    }
    try sink.add(bytes.len, 0, .warning, "file ended without the 0x3b trailer");
}

/// Walk a sub-block chain starting at `pos`; returns offset just past the
/// 0x00 terminator, or null when truncated.
fn subBlockEnd(bytes: []const u8, pos: usize) ?usize {
    var p = pos;
    while (p < bytes.len) {
        const n = bytes[p];
        if (n == 0) return p + 1;
        if (bytes.len - p < 1 + @as(usize, n)) return null;
        p += 1 + @as(usize, n);
    }
    return null;
}

fn parseExtension(bytes: []const u8, start: usize, sink: *Sink) !usize {
    try sink.add(start, 1, .type_tag, "extension introducer 0x21 '!'");
    if (bytes.len - start < 2) {
        try sink.add(start + 1, bytes.len - start - 1, .warning, "truncated extension");
        return 0;
    }
    const label = bytes[start + 1];
    switch (label) {
        0xf9 => {
            try sink.addDepth(start + 1, 1, .type_tag, 1, "label 0xf9: Graphic Control Extension (GIF89a)");
            if (bytes.len - start < 8 or bytes[start + 2] != 4) {
                try sink.add(start + 2, @min(bytes.len - start - 2, 6), .warning, "malformed GCE (block size must be 4)");
                return subBlockEnd(bytes, start + 2) orelse 0;
            }
            try sink.addDepth(start + 2, 1, .size, 1, "block size = 4");
            const flags = bytes[start + 3];
            const disposal = (flags >> 2) & 0x07;
            const transparent = flags & 0x01 != 0;
            try sink.addfDepth(start + 3, 1, .field, 1, "flags: disposal={d} ({s}), transparency={s}", .{
                disposal, disposalName(disposal), if (transparent) "on" else "off",
            });
            const delay = std.mem.readInt(u16, bytes[start + 4 ..][0..2], .little);
            try sink.addfDepth(start + 4, 2, .field, 1, "frame delay = {d} x 1/100 s = {d} ms", .{ delay, @as(u32, delay) * 10 });
            try sink.addfDepth(start + 6, 1, .field, 1, "transparent color index = {d}{s}", .{
                bytes[start + 6], if (transparent) "" else " (unused)",
            });
            if (bytes[start + 7] == 0) {
                try sink.addDepth(start + 7, 1, .padding, 1, "block terminator 0x00");
                return start + 8;
            }
            try sink.add(start + 7, 1, .warning, "expected 0x00 block terminator");
            return subBlockEnd(bytes, start + 7) orelse 0;
        },
        0xfe => {
            try sink.addDepth(start + 1, 1, .type_tag, 1, "label 0xfe: Comment Extension");
            return annotateSubBlocks(bytes, start + 2, "comment text", sink);
        },
        0xff => {
            try sink.addDepth(start + 1, 1, .type_tag, 1, "label 0xff: Application Extension");
            if (bytes.len - start >= 14 and bytes[start + 2] == 11) {
                try sink.addDepth(start + 2, 1, .size, 1, "block size = 11");
                const app = try core.asciiTag(sink.arena, bytes[start + 3 .. start + 14]);
                const note = if (std.mem.startsWith(u8, app, "NETSCAPE"))
                    " -- the de-facto animation loop-count extension"
                else
                    "";
                try sink.addfDepth(start + 3, 11, .field, 1, "application id = \"{s}\"{s}", .{ app, note });
                return annotateSubBlocks(bytes, start + 14, "application data (NETSCAPE: 01 + loop count u16le)", sink);
            }
            return annotateSubBlocks(bytes, start + 2, "application data", sink);
        },
        0x01 => {
            try sink.addDepth(start + 1, 1, .type_tag, 1, "label 0x01: Plain Text Extension (rarely supported)");
            return annotateSubBlocks(bytes, start + 2, "plain text data", sink);
        },
        else => {
            try sink.addfDepth(start + 1, 1, .warning, 1, "unknown extension label 0x{x:0>2}", .{label});
            return annotateSubBlocks(bytes, start + 2, "unknown extension data", sink);
        },
    }
}

fn annotateSubBlocks(bytes: []const u8, pos: usize, what: []const u8, sink: *Sink) !usize {
    const end = subBlockEnd(bytes, pos) orelse {
        try sink.add(pos, bytes.len - pos, .warning, "truncated sub-block chain");
        return 0;
    };
    if (end - 1 > pos) {
        try sink.addfDepth(pos, end - 1 - pos, .data, 1, "{s} (sub-blocks: [len][bytes]...)", .{what});
    }
    try sink.addDepth(end - 1, 1, .padding, 1, "sub-block terminator 0x00");
    return end;
}

fn parseImage(bytes: []const u8, start: usize, sink: *Sink) !usize {
    try sink.add(start, 1, .type_tag, "image separator 0x2c ',' -- an image (frame) follows");
    if (bytes.len - start < 10) {
        try sink.add(start + 1, bytes.len - start - 1, .warning, "truncated image descriptor");
        return 0;
    }
    const left = std.mem.readInt(u16, bytes[start + 1 ..][0..2], .little);
    const top = std.mem.readInt(u16, bytes[start + 3 ..][0..2], .little);
    const w = std.mem.readInt(u16, bytes[start + 5 ..][0..2], .little);
    const h = std.mem.readInt(u16, bytes[start + 7 ..][0..2], .little);
    const flags = bytes[start + 9];
    const has_lct = flags & 0x80 != 0;
    const interlaced = flags & 0x40 != 0;
    const lct_size = @as(usize, 2) << @intCast(flags & 0x07);
    try sink.addfDepth(start + 1, 2, .field, 1, "image left = {d}", .{left});
    try sink.addfDepth(start + 3, 2, .field, 1, "image top = {d}", .{top});
    try sink.addfDepth(start + 5, 2, .field, 1, "image width = {d} px", .{w});
    try sink.addfDepth(start + 7, 2, .field, 1, "image height = {d} px", .{h});
    try sink.addfDepth(start + 9, 1, .field, 1, "flags: local color table={s}, interlaced={s}", .{
        if (has_lct) "yes" else "no", if (interlaced) "yes" else "no",
    });

    var pos = start + 10;
    if (has_lct) {
        const table_bytes = lct_size * 3;
        if (bytes.len - pos < table_bytes) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated local color table");
            return 0;
        }
        try sink.addfDepth(pos, table_bytes, .data, 1, "Local Color Table: {d} colors x 3 bytes", .{lct_size});
        pos += table_bytes;
    }
    if (pos >= bytes.len) {
        try sink.add(bytes.len, 0, .warning, "truncated before LZW minimum code size");
        return 0;
    }
    try sink.addfDepth(pos, 1, .field, 1, "LZW minimum code size = {d} bits", .{bytes[pos]});
    return annotateSubBlocks(bytes, pos + 1, "LZW-compressed pixel data", sink);
}

fn disposalName(d: u8) []const u8 {
    return switch (d) {
        0 => "unspecified",
        1 => "keep frame",
        2 => "restore background",
        3 => "restore previous",
        else => "reserved",
    };
}
