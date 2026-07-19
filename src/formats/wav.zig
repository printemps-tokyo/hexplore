//! WAV (RIFF/WAVE audio) annotator.
//!
//! WAV is the classic example of a RIFF container:
//!
//!     "RIFF"  4 bytes   container magic
//!     size    4 bytes   little-endian: bytes remaining after this field
//!     "WAVE"  4 bytes   form type
//!     chunks, each: [id 4cc][size u32le][data][pad byte if size is odd]
//!
//! The "fmt " chunk describes the encoding, "data" holds the samples.
//! Everything is little-endian (RIFF was born on x86; its big-endian
//! sibling RIFX never caught on).

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "wav",
    .name = "WAV audio (RIFF)",
    .description = "RIFF container: [\"RIFF\"][size][\"WAVE\"], then chunks [id 4cc][size u32le][data][pad]",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 12 and
        std.mem.eql(u8, bytes[0..4], "RIFF") and
        std.mem.eql(u8, bytes[8..12], "WAVE");
}

const FmtInfo = struct {
    byte_rate: u32 = 0,
    channels: u16 = 0,
    bits: u16 = 0,
    sample_rate: u32 = 0,
};

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (bytes.len < 12) {
        try sink.add(0, bytes.len, .warning, "too short to be a RIFF/WAVE file (needs at least 12 bytes)");
        return;
    }
    try sink.add(0, 4, .magic, "\"RIFF\" -- Resource Interchange File Format container");
    const riff_size = std.mem.readInt(u32, bytes[4..8], .little);
    const expected = bytes.len -| 8;
    if (riff_size == expected) {
        try sink.addf(4, 4, .size, "RIFF size = {d} (file length minus these first 8 bytes -- checks out)", .{riff_size});
    } else {
        try sink.addf(4, 4, .warning, "RIFF size = {d}, but file has {d} bytes after this field", .{ riff_size, expected });
    }
    try sink.add(8, 4, .magic, "form type \"WAVE\" -- this RIFF file is audio");

    var fmt_info = FmtInfo{};
    var pos: usize = 12;
    while (pos < bytes.len) {
        if (bytes.len - pos < 8) {
            try sink.add(pos, bytes.len - pos, .warning, "truncated: not enough bytes for a chunk header");
            return;
        }
        const id = bytes[pos..][0..4];
        const size = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], .little);
        const tag = try core.asciiTag(sink.arena, id);
        try sink.addf(pos, 4, .type_tag, "chunk id \"{s}\" -- {s}", .{ tag, describeChunk(id) });
        try sink.addf(pos + 4, 4, .size, "chunk size = {d} bytes (little-endian)", .{size});

        const data_start = pos + 8;
        if (bytes.len - data_start < size) {
            try sink.add(data_start, bytes.len - data_start, .warning, "truncated: chunk data runs past end of file");
            return;
        }
        const data = bytes[data_start .. data_start + size];
        try annotateChunk(id, data, data_start, &fmt_info, sink);

        pos = data_start + size;
        if (size % 2 == 1 and pos < bytes.len) {
            try sink.add(pos, 1, .padding, "pad byte (chunks are word-aligned; odd sizes get one)");
            pos += 1;
        }
    }
}

fn describeChunk(id: *const [4]u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "fmt ", "format description (note the trailing space in the id)" },
        .{ "data", "the actual audio samples" },
        .{ "fact", "sample count, required for non-PCM encodings" },
        .{ "LIST", "container for sub-chunks (usually INFO metadata)" },
        .{ "cue ", "cue points (markers)" },
        .{ "smpl", "sampler loop points" },
        .{ "bext", "Broadcast Wave Format metadata" },
        .{ "id3 ", "embedded ID3 tag" },
        .{ "PEAK", "peak amplitude info" },
        .{ "JUNK", "reserved/alignment filler, meant to be skipped" },
    });
    return map.get(id) orelse "unrecognized chunk";
}

fn annotateChunk(id: *const [4]u8, data: []const u8, off: usize, fmt_info: *FmtInfo, sink: *Sink) !void {
    if (std.mem.eql(u8, id, "fmt ") and data.len >= 16) {
        const audio_format = std.mem.readInt(u16, data[0..2], .little);
        const channels = std.mem.readInt(u16, data[2..4], .little);
        const sample_rate = std.mem.readInt(u32, data[4..8], .little);
        const byte_rate = std.mem.readInt(u32, data[8..12], .little);
        const block_align = std.mem.readInt(u16, data[12..14], .little);
        const bits = std.mem.readInt(u16, data[14..16], .little);
        fmt_info.* = .{ .byte_rate = byte_rate, .channels = channels, .bits = bits, .sample_rate = sample_rate };

        try sink.addfDepth(off, 2, .field, 1, "audio format = {d} ({s})", .{ audio_format, formatName(audio_format) });
        try sink.addfDepth(off + 2, 2, .field, 1, "channels = {d} ({s})", .{ channels, channelName(channels) });
        try sink.addfDepth(off + 4, 4, .field, 1, "sample rate = {d} Hz", .{sample_rate});
        try sink.addfDepth(off + 8, 4, .field, 1, "byte rate = {d} B/s (= rate x channels x bits/8)", .{byte_rate});
        try sink.addfDepth(off + 12, 2, .field, 1, "block align = {d} bytes per sample frame", .{block_align});
        try sink.addfDepth(off + 14, 2, .field, 1, "bits per sample = {d}", .{bits});
        if (data.len > 16) {
            try sink.addfDepth(off + 16, data.len - 16, .data, 1, "format extension ({d} bytes)", .{data.len - 16});
        }
        return;
    }
    if (std.mem.eql(u8, id, "data")) {
        if (fmt_info.byte_rate > 0) {
            const ms = @as(u64, data.len) * 1000 / fmt_info.byte_rate;
            try sink.addfDepth(off, data.len, .data, 1, "sample data: {d} bytes = about {d}.{d:0>3} s of audio ({d}-bit, {d} ch @ {d} Hz)", .{
                data.len, ms / 1000, ms % 1000, fmt_info.bits, fmt_info.channels, fmt_info.sample_rate,
            });
        } else {
            try sink.addDepth(off, data.len, .data, 1, "sample data (no fmt chunk seen yet, cannot compute duration)");
        }
        return;
    }
    if (std.mem.eql(u8, id, "fact") and data.len >= 4) {
        const frames = std.mem.readInt(u32, data[0..4], .little);
        try sink.addfDepth(off, 4, .field, 1, "sample frames = {d}", .{frames});
        if (data.len > 4) try sink.addDepth(off + 4, data.len - 4, .data, 1, "extra fact data");
        return;
    }
    if (std.mem.eql(u8, id, "LIST") and data.len >= 4) {
        const list_type = try core.asciiTag(sink.arena, data[0..4]);
        try sink.addfDepth(off, 4, .type_tag, 1, "list type \"{s}\"{s}", .{
            list_type,
            if (std.mem.eql(u8, data[0..4], "INFO")) " -- standard tag metadata" else "",
        });
        // INFO sub-chunks: [id 4cc][size u32le][text].
        var p: usize = 4;
        while (p + 8 <= data.len) {
            const sub_id = try core.asciiTag(sink.arena, data[p .. p + 4]);
            const sub_size = std.mem.readInt(u32, data[p + 4 ..][0..4], .little);
            if (data.len - p - 8 < sub_size) break;
            const raw = data[p + 8 .. p + 8 + sub_size];
            const text = std.mem.trimEnd(u8, raw, "\x00");
            try sink.addfDepth(off + p, 4, .type_tag, 2, "tag \"{s}\" ({s})", .{ sub_id, infoTagName(data[p .. p + 4]) });
            try sink.addfDepth(off + p + 4, 4, .size, 2, "size = {d}", .{sub_size});
            const shown = try core.asciiTag(sink.arena, text[0..@min(text.len, 40)]);
            try sink.addfDepth(off + p + 8, sub_size, .field, 2, "value = \"{s}\"", .{shown});
            p += 8 + sub_size;
            if (sub_size % 2 == 1 and p < data.len) {
                try sink.addDepth(off + p, 1, .padding, 2, "pad byte");
                p += 1;
            }
        }
        if (p < data.len) {
            try sink.addDepth(off + p, data.len - p, .data, 2, "remaining list bytes");
        }
        return;
    }
    if (data.len > 0) {
        try sink.addDepth(off, data.len, .data, 1, "chunk data");
    }
}

fn formatName(f: u16) []const u8 {
    return switch (f) {
        1 => "PCM, uncompressed integer samples",
        3 => "IEEE float",
        6 => "A-law",
        7 => "mu-law",
        0x11 => "IMA ADPCM",
        0x55 => "MP3",
        0xfffe => "WAVE_FORMAT_EXTENSIBLE (real format in the extension)",
        else => "unknown/compressed",
    };
}

fn channelName(c: u16) []const u8 {
    return switch (c) {
        1 => "mono",
        2 => "stereo",
        else => "multichannel",
    };
}

fn infoTagName(id: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "INAM", "title" },
        .{ "IART", "artist" },
        .{ "IPRD", "album/product" },
        .{ "ICRD", "creation date" },
        .{ "ISFT", "software" },
        .{ "ICMT", "comment" },
        .{ "IGNR", "genre" },
        .{ "ICOP", "copyright" },
    });
    return map.get(id) orelse "info tag";
}
