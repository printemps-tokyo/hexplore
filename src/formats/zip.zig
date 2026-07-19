//! ZIP archive annotator.
//!
//! A ZIP file is a sequence of records, each introduced by a "PK" signature:
//!
//!     PK\x03\x04  local file header   (before each file's data)
//!     PK\x07\x08  data descriptor     (sizes written after streamed data)
//!     PK\x01\x02  central directory   (the real index, near the end)
//!     PK\x05\x06  end of central directory record
//!
//! Readers are supposed to find the end-of-central-directory record first
//! and trust the central directory, not the local headers -- which is why
//! two different tools can disagree about what is inside the same ZIP.
//! All integers are little-endian.

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "zip",
    .name = "ZIP archive",
    .description = "records led by PK signatures: local headers + file data, then central directory + end record",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 4 and bytes[0] == 'P' and bytes[1] == 'K' and
        ((bytes[2] == 3 and bytes[3] == 4) or
            (bytes[2] == 5 and bytes[3] == 6) or // empty archive
            (bytes[2] == 7 and bytes[3] == 8)); // spanned archive marker
}

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    var pos: usize = 0;
    while (pos < bytes.len) {
        const remaining = bytes.len - pos;
        if (remaining < 4) {
            try sink.add(pos, remaining, .warning, "trailing bytes too short for a PK signature");
            return;
        }
        if (bytes[pos] != 'P' or bytes[pos + 1] != 'K') {
            try sink.addf(pos, remaining, .warning, "expected a PK signature at 0x{x}; stopping (self-extracting stubs and junk are skipped by real readers via the end record)", .{pos});
            return;
        }
        const kind = std.mem.readInt(u16, bytes[pos + 2 ..][0..2], .little);
        switch (kind) {
            0x0403 => pos = try localHeader(bytes, pos, sink) orelse return,
            0x0201 => pos = try centralHeader(bytes, pos, sink) orelse return,
            0x0605 => {
                pos = try endRecord(bytes, pos, sink) orelse return;
                if (pos < bytes.len) {
                    try sink.add(pos, bytes.len - pos, .warning, "bytes after the end-of-central-directory record");
                }
                return;
            },
            0x0807 => pos = try dataDescriptor(bytes, pos, sink) orelse return,
            0x0606 => {
                try sink.add(pos, 4, .type_tag, "PK\\x06\\x06: ZIP64 end of central directory (64-bit sizes)");
                pos = try skipZip64End(bytes, pos, sink) orelse return;
            },
            0x0607 => {
                if (remaining < 20) {
                    try sink.add(pos, remaining, .warning, "truncated ZIP64 end-of-central-directory locator");
                    return;
                }
                try sink.add(pos, 20, .type_tag, "PK\\x06\\x07: ZIP64 end-of-central-directory locator");
                pos += 20;
            },
            else => {
                try sink.addf(pos, remaining, .warning, "unknown PK record 0x{x:0>4}; stopping", .{kind});
                return;
            },
        }
    }
    try sink.add(bytes.len, 0, .warning, "file ended without an end-of-central-directory record");
}

fn methodName(method: u16) []const u8 {
    return switch (method) {
        0 => "stored, no compression",
        8 => "deflate",
        9 => "deflate64",
        12 => "bzip2",
        14 => "LZMA",
        93 => "zstd",
        99 => "AES encrypted",
        else => "unknown method",
    };
}

fn dosDate(sink: *Sink, off: usize, depth: u8, time: u16, date: u16) !void {
    try sink.addfDepth(off, 2, .field, depth, "mod time = {d:0>2}:{d:0>2}:{d:0>2} (MS-DOS: 2-second resolution)", .{
        (time >> 11) & 0x1f, (time >> 5) & 0x3f, @as(u32, time & 0x1f) * 2,
    });
    try sink.addfDepth(off + 2, 2, .field, depth, "mod date = {d}-{d:0>2}-{d:0>2} (MS-DOS: year is 1980 + {d})", .{
        1980 + @as(u32, date >> 9), (date >> 5) & 0x0f, date & 0x1f, date >> 9,
    });
}

/// Returns the offset after the record, or null on fatal truncation.
fn localHeader(bytes: []const u8, start: usize, sink: *Sink) !?usize {
    try sink.add(start, 4, .magic, "PK\\x03\\x04: local file header");
    if (bytes.len - start < 30) {
        try sink.add(start + 4, bytes.len - start - 4, .warning, "truncated local file header (needs 30 bytes)");
        return null;
    }
    const h = bytes[start..];
    const version = std.mem.readInt(u16, h[4..6], .little);
    const flags = std.mem.readInt(u16, h[6..8], .little);
    const method = std.mem.readInt(u16, h[8..10], .little);
    const mtime = std.mem.readInt(u16, h[10..12], .little);
    const mdate = std.mem.readInt(u16, h[12..14], .little);
    const crc = std.mem.readInt(u32, h[14..18], .little);
    const comp_size = std.mem.readInt(u32, h[18..22], .little);
    const uncomp_size = std.mem.readInt(u32, h[22..26], .little);
    const name_len = std.mem.readInt(u16, h[26..28], .little);
    const extra_len = std.mem.readInt(u16, h[28..30], .little);
    const streamed = flags & 0x08 != 0;

    try sink.addfDepth(start + 4, 2, .field, 1, "version needed to extract = {d}.{d}", .{ version / 10, version % 10 });
    try sink.addfDepth(start + 6, 2, .field, 1, "flags = 0x{x:0>4}{s}{s}", .{
        flags,
        if (flags & 0x01 != 0) " [encrypted]" else "",
        if (streamed) " [bit 3: sizes follow data in a descriptor]" else "",
    });
    try sink.addfDepth(start + 8, 2, .field, 1, "compression method = {d} ({s})", .{ method, methodName(method) });
    try dosDate(sink, start + 10, 1, mtime, mdate);
    try sink.addfDepth(start + 14, 4, .checksum, 1, "CRC-32 of uncompressed data = 0x{x:0>8}{s}", .{ crc, if (streamed) " (0 here; real value in descriptor)" else "" });
    try sink.addfDepth(start + 18, 4, .size, 1, "compressed size = {d}", .{comp_size});
    try sink.addfDepth(start + 22, 4, .size, 1, "uncompressed size = {d}", .{uncomp_size});
    try sink.addfDepth(start + 26, 2, .size, 1, "file name length = {d}", .{name_len});
    try sink.addfDepth(start + 28, 2, .size, 1, "extra field length = {d}", .{extra_len});

    var pos = start + 30;
    if (name_len > 0) {
        if (bytes.len - pos < name_len) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: file name runs past end of file");
            return null;
        }
        const name = try core.asciiTag(sink.arena, bytes[pos .. pos + name_len]);
        try sink.addfDepth(pos, name_len, .field, 1, "file name = \"{s}\"", .{name});
        pos += name_len;
    }
    if (extra_len > 0) {
        if (bytes.len - pos < extra_len) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: extra field runs past end of file");
            return null;
        }
        try sink.addfDepth(pos, extra_len, .data, 1, "extra field ({d} bytes of [id u16][size u16][data] entries)", .{extra_len});
        pos += extra_len;
    }
    if (comp_size > 0) {
        if (bytes.len - pos < comp_size) {
            try sink.addf(pos, bytes.len - pos, .warning, "truncated: compressed size claims {d} bytes but only {d} remain", .{ comp_size, bytes.len - pos });
            return null;
        }
        try sink.addfDepth(pos, comp_size, .data, 1, "file data ({d} bytes, {s})", .{ comp_size, methodName(method) });
        pos += comp_size;
    } else if (streamed) {
        // Sizes unknown until the data descriptor: scan for its signature.
        if (std.mem.indexOfPos(u8, bytes, pos, "PK\x07\x08")) |desc| {
            if (desc > pos) {
                try sink.addfDepth(pos, desc - pos, .data, 1, "file data ({d} bytes, streamed; size only known from the descriptor below)", .{desc - pos});
            }
            pos = desc;
        } else {
            try sink.add(pos, bytes.len - pos, .warning, "streamed entry but no data descriptor signature found");
            return null;
        }
    }
    return pos;
}

fn dataDescriptor(bytes: []const u8, start: usize, sink: *Sink) !?usize {
    try sink.add(start, 4, .magic, "PK\\x07\\x08: data descriptor (sizes for the streamed entry above)");
    if (bytes.len - start < 16) {
        try sink.add(start + 4, bytes.len - start - 4, .warning, "truncated data descriptor");
        return null;
    }
    const h = bytes[start..];
    try sink.addfDepth(start + 4, 4, .checksum, 1, "CRC-32 = 0x{x:0>8}", .{std.mem.readInt(u32, h[4..8], .little)});
    try sink.addfDepth(start + 8, 4, .size, 1, "compressed size = {d}", .{std.mem.readInt(u32, h[8..12], .little)});
    try sink.addfDepth(start + 12, 4, .size, 1, "uncompressed size = {d}", .{std.mem.readInt(u32, h[12..16], .little)});
    return start + 16;
}

fn centralHeader(bytes: []const u8, start: usize, sink: *Sink) !?usize {
    try sink.add(start, 4, .magic, "PK\\x01\\x02: central directory entry (the archive's real index)");
    if (bytes.len - start < 46) {
        try sink.add(start + 4, bytes.len - start - 4, .warning, "truncated central directory entry (needs 46 bytes)");
        return null;
    }
    const h = bytes[start..];
    const made_by = std.mem.readInt(u16, h[4..6], .little);
    const method = std.mem.readInt(u16, h[10..12], .little);
    const crc = std.mem.readInt(u32, h[16..20], .little);
    const comp_size = std.mem.readInt(u32, h[20..24], .little);
    const uncomp_size = std.mem.readInt(u32, h[24..28], .little);
    const name_len = std.mem.readInt(u16, h[28..30], .little);
    const extra_len = std.mem.readInt(u16, h[30..32], .little);
    const comment_len = std.mem.readInt(u16, h[32..34], .little);
    const local_off = std.mem.readInt(u32, h[42..46], .little);

    const host: []const u8 = switch (made_by >> 8) {
        0 => "MS-DOS/FAT",
        3 => "Unix",
        10 => "Windows NTFS",
        19 => "macOS",
        else => "other host",
    };
    try sink.addfDepth(start + 4, 2, .field, 1, "version made by = {d}.{d} on {s}", .{ (made_by & 0xff) / 10, (made_by & 0xff) % 10, host });
    try sink.addfDepth(start + 6, 2, .field, 1, "version needed = {d}.{d}", .{ std.mem.readInt(u16, h[6..8], .little) / 10, std.mem.readInt(u16, h[6..8], .little) % 10 });
    try sink.addfDepth(start + 8, 2, .field, 1, "flags = 0x{x:0>4}", .{std.mem.readInt(u16, h[8..10], .little)});
    try sink.addfDepth(start + 10, 2, .field, 1, "compression method = {d} ({s})", .{ method, methodName(method) });
    try dosDate(sink, start + 12, 1, std.mem.readInt(u16, h[12..14], .little), std.mem.readInt(u16, h[14..16], .little));
    try sink.addfDepth(start + 16, 4, .checksum, 1, "CRC-32 = 0x{x:0>8}", .{crc});
    try sink.addfDepth(start + 20, 4, .size, 1, "compressed size = {d}", .{comp_size});
    try sink.addfDepth(start + 24, 4, .size, 1, "uncompressed size = {d}", .{uncomp_size});
    try sink.addfDepth(start + 28, 2, .size, 1, "file name length = {d}", .{name_len});
    try sink.addfDepth(start + 30, 2, .size, 1, "extra field length = {d}", .{extra_len});
    try sink.addfDepth(start + 32, 2, .size, 1, "comment length = {d}", .{comment_len});
    try sink.addfDepth(start + 34, 2, .field, 1, "disk number start = {d}", .{std.mem.readInt(u16, h[34..36], .little)});
    try sink.addfDepth(start + 36, 2, .field, 1, "internal attributes = 0x{x:0>4}", .{std.mem.readInt(u16, h[36..38], .little)});
    try sink.addfDepth(start + 38, 4, .field, 1, "external attributes = 0x{x:0>8} (upper 16 bits: Unix mode on Unix hosts)", .{std.mem.readInt(u32, h[38..42], .little)});
    try sink.addfDepth(start + 42, 4, .field, 1, "local header offset = 0x{x:0>8} ({d})", .{ local_off, local_off });

    var pos = start + 46;
    const var_fields = [_]struct { len: usize, what: []const u8 }{
        .{ .len = name_len, .what = "file name" },
        .{ .len = extra_len, .what = "extra field" },
        .{ .len = comment_len, .what = "file comment" },
    };
    for (var_fields) |vf| {
        if (vf.len == 0) continue;
        if (bytes.len - pos < vf.len) {
            try sink.addf(pos, bytes.len - pos, .warning, "truncated: {s} runs past end of file", .{vf.what});
            return null;
        }
        if (std.mem.eql(u8, vf.what, "extra field")) {
            try sink.addfDepth(pos, vf.len, .data, 1, "extra field ({d} bytes)", .{vf.len});
        } else {
            const text = try core.asciiTag(sink.arena, bytes[pos .. pos + @min(vf.len, 60)]);
            try sink.addfDepth(pos, vf.len, .field, 1, "{s} = \"{s}\"", .{ vf.what, text });
        }
        pos += vf.len;
    }
    return pos;
}

fn endRecord(bytes: []const u8, start: usize, sink: *Sink) !?usize {
    try sink.add(start, 4, .magic, "PK\\x05\\x06: end of central directory -- readers locate this first");
    if (bytes.len - start < 22) {
        try sink.add(start + 4, bytes.len - start - 4, .warning, "truncated end record (needs 22 bytes)");
        return null;
    }
    const h = bytes[start..];
    const total = std.mem.readInt(u16, h[10..12], .little);
    const cd_size = std.mem.readInt(u32, h[12..16], .little);
    const cd_off = std.mem.readInt(u32, h[16..20], .little);
    const comment_len = std.mem.readInt(u16, h[20..22], .little);
    try sink.addfDepth(start + 4, 2, .field, 1, "this disk number = {d}", .{std.mem.readInt(u16, h[4..6], .little)});
    try sink.addfDepth(start + 6, 2, .field, 1, "central directory start disk = {d}", .{std.mem.readInt(u16, h[6..8], .little)});
    try sink.addfDepth(start + 8, 2, .field, 1, "entries on this disk = {d}", .{std.mem.readInt(u16, h[8..10], .little)});
    try sink.addfDepth(start + 10, 2, .field, 1, "total entries = {d}", .{total});
    try sink.addfDepth(start + 12, 4, .size, 1, "central directory size = {d} bytes", .{cd_size});
    try sink.addfDepth(start + 16, 4, .field, 1, "central directory offset = 0x{x:0>8} ({d})", .{ cd_off, cd_off });
    try sink.addfDepth(start + 20, 2, .size, 1, "archive comment length = {d}", .{comment_len});
    var pos = start + 22;
    if (comment_len > 0) {
        if (bytes.len - pos < comment_len) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated archive comment");
            return null;
        }
        const text = try core.asciiTag(sink.arena, bytes[pos .. pos + @min(comment_len, 60)]);
        try sink.addfDepth(pos, comment_len, .field, 1, "archive comment = \"{s}\"", .{text});
        pos += comment_len;
    }
    return pos;
}

fn skipZip64End(bytes: []const u8, start: usize, sink: *Sink) !?usize {
    if (bytes.len - start < 12) {
        try sink.add(start + 4, bytes.len - start - 4, .warning, "truncated ZIP64 end record");
        return null;
    }
    const rec_size = std.mem.readInt(u64, bytes[start + 4 ..][0..8], .little);
    try sink.addfDepth(start + 4, 8, .size, 1, "size of this record after these 12 bytes = {d}", .{rec_size});
    const body = start + 12;
    if (rec_size > bytes.len - body) {
        try sink.add(body, bytes.len - body, .warning, "truncated: ZIP64 end record runs past end of file");
        return null;
    }
    const size: usize = @intCast(rec_size);
    try sink.addDepth(body, size, .data, 1, "ZIP64 end record body (64-bit entry counts and offsets)");
    return body + size;
}
