//! WebAssembly binary module annotator.
//!
//! A module (WebAssembly Core Specification, section 5) is:
//!
//!     00 61 73 6d    magic "\0asm"
//!     01 00 00 00    version 1, little-endian u32
//!     sections, each: [id byte][size: unsigned LEB128][contents]
//!
//! Section ids: 0 custom (a name, then anything), 1 type, 2 import,
//! 3 function, 4 table, 5 memory, 6 global, 7 export, 8 start, 9 element,
//! 10 code, 11 data, 12 data count, 13 tag. Counts and indices inside are
//! LEB128 too, so a number's byte length depends on its value: the format's
//! main lesson.

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "wasm",
    .name = "WebAssembly module",
    .description = "\"\\0asm\" + version, then sections [id][size LEB128][contents]",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 8 and std.mem.eql(u8, bytes[0..4], "\x00asm");
}

const Leb = struct { value: u64, len: usize };

/// Reads an unsigned LEB128 u32 (at most 5 bytes).
fn readLeb(bytes: []const u8, pos: usize, max_bytes: usize) ?Leb {
    _ = max_bytes;
    return readUleb(bytes, pos, 32);
}

/// Reads an unsigned LEB128 of `bits` (32 or 64) bits: at most
/// ceil(bits / 7) bytes, and the unused high bits of the last byte must be
/// zero (WebAssembly core spec 5.2.2).
fn readUleb(bytes: []const u8, pos: usize, comptime bits: u7) ?Leb {
    const max_bytes = (bits + 6) / 7;
    var result: u64 = 0;
    var i: usize = 0;
    while (i < max_bytes and pos < bytes.len and bytes.len - pos > i) : (i += 1) {
        const b = bytes[pos + i];
        const shift: u7 = @intCast(7 * i);
        if (i == max_bytes - 1) {
            const room = bits - shift; // value bits left in the last byte
            if (b & 0x80 != 0 or (b & 0x7f) >> @intCast(room) != 0) return null;
        }
        result |= @as(u64, b & 0x7f) << @intCast(shift);
        if (b & 0x80 == 0) return .{ .value = result, .len = i + 1 };
    }
    return null;
}

fn sectionName(id: u8) []const u8 {
    return switch (id) {
        0 => "custom",
        1 => "type -- function signatures",
        2 => "import -- functions, tables, memories, globals from the host",
        3 => "function -- the type index of each defined function",
        4 => "table",
        5 => "memory -- linear memory limits (64 KiB pages)",
        6 => "global",
        7 => "export -- names the host can see",
        8 => "start -- function run on instantiation",
        9 => "element -- table initializers",
        10 => "code -- function bodies",
        11 => "data -- memory initializers",
        12 => "data count",
        13 => "tag -- exception tags",
        else => "unknown section id",
    };
}

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (!detect(bytes)) {
        try sink.add(0, bytes.len, .warning, "not WebAssembly: expected \"\\0asm\" and a version");
        return;
    }
    try sink.add(0, 4, .magic, "magic \"\\0asm\"");
    const version = std.mem.readInt(u32, bytes[4..8], .little);
    if (version == 1) {
        try sink.add(4, 4, .field, "version = 1 (little-endian u32)");
    } else {
        try sink.addf(4, 4, .warning, "version = {d}; only 1 is defined for modules (0x0d is a component-model layer)", .{version});
    }

    var pos: usize = 8;
    var last_id: u8 = 0;
    while (pos < bytes.len) {
        const id = bytes[pos];
        const size = readLeb(bytes, pos + 1, 5) orelse {
            try sink.add(pos, bytes.len - pos, .warning, "truncated or malformed section header");
            return;
        };
        try sink.addf(pos, 1, .type_tag, "section id {d}: {s}", .{ id, sectionName(id) });
        try sink.addf(pos + 1, size.len, .size, "section size = {d} bytes (LEB128, {d} byte{s})", .{ size.value, size.len, if (size.len == 1) "" else "s" });
        const start = pos + 1 + size.len;
        const end = start + size.value;
        if (end > bytes.len) {
            try sink.add(start, bytes.len - start, .warning, "truncated: section runs past end of file");
            return;
        }
        if (id != 0 and id <= 13) {
            const order = sectionOrder(id);
            if (order <= sectionOrder(last_id) and last_id != 0) {
                try sink.add(start, 0, .warning, "out of order or repeated section (non-custom sections have a fixed order)");
            }
            last_id = id;
        }
        try sectionBody(id, bytes[start..end], start, sink);
        pos = end;
    }
}

/// Position of a non-custom section in the required order: type, import,
/// function, table, memory, tag, global, export, start, element, data count,
/// code, data.
fn sectionOrder(id: u8) u8 {
    return switch (id) {
        1...5 => id,
        13 => 6,
        6...9 => id + 1,
        12 => 11,
        10 => 12,
        11 => 13,
        else => 0,
    };
}

fn sectionBody(id: u8, body: []const u8, off: usize, sink: *Sink) !void {
    if (body.len == 0) return;
    switch (id) {
        0 => {
            const n = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed custom section name");
            if (n.len + n.value > body.len) return sink.addDepth(off, body.len, .warning, 1, "custom section name runs past the section");
            const name = try core.asciiTag(sink.arena, body[n.len .. n.len + n.value]);
            try sink.addfDepth(off, n.len, .size, 1, "name length = {d}", .{n.value});
            try sink.addfDepth(off + n.len, n.value, .field, 1, "custom section name \"{s}\"{s}", .{ name, customHint(name) });
            const rest = n.len + n.value;
            if (rest < body.len) try sink.addfDepth(off + rest, body.len - rest, .data, 1, "custom payload ({d} bytes)", .{body.len - rest});
        },
        1 => try typeSection(body, off, sink),
        2, 7 => try namedEntries(id, body, off, sink),
        3 => try vectorCount(body, off, sink, "function count = {d} (then one type index each)"),
        10 => try codeSection(body, off, sink),
        8 => {
            const f = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed start index");
            try sink.addfDepth(off, f.len, .field, 1, "start function index = {d}", .{f.value});
            if (f.len < body.len) try sink.addDepth(off + f.len, body.len - f.len, .warning, 1, "extra bytes in the start section");
        },
        5 => try memorySection(body, off, sink),
        else => try vectorCount(body, off, sink, "entry count = {d}"),
    }
}

fn customHint(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "name")) return " -- debug names for functions and locals";
    if (std.mem.eql(u8, name, "producers")) return " -- toolchain that built the module";
    if (std.mem.eql(u8, name, "target_features")) return " -- features the module was built for";
    if (std.mem.startsWith(u8, name, ".debug")) return " -- DWARF debug info";
    if (std.mem.eql(u8, name, "sourceMappingURL")) return " -- where the source map lives";
    return "";
}

fn vectorCount(body: []const u8, off: usize, sink: *Sink, comptime fmt: []const u8) !void {
    const n = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed count");
    try sink.addfDepth(off, n.len, .size, 1, fmt, .{n.value});
    if (n.len < body.len) try sink.addfDepth(off + n.len, body.len - n.len, .data, 1, "entries ({d} bytes)", .{body.len - n.len});
}

fn valType(b: u8) []const u8 {
    return switch (b) {
        0x7f => "i32",
        0x7e => "i64",
        0x7d => "f32",
        0x7c => "f64",
        0x7b => "v128",
        0x70 => "funcref",
        0x6f => "externref",
        else => "?",
    };
}

fn typeSection(body: []const u8, off: usize, sink: *Sink) !void {
    const n = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed count");
    try sink.addfDepth(off, n.len, .size, 1, "type count = {d}", .{n.value});
    var p = n.len;
    var i: u64 = 0;
    while (i < n.value) : (i += 1) {
        if (p >= body.len or body[p] != 0x60) break;
        const start = p;
        p += 1;
        var sig: std.ArrayList(u8) = .empty;
        try sig.appendSlice(sink.arena, "(");
        for (0..2) |half| {
            const k = readLeb(body, p, 5) orelse break;
            p += k.len;
            if (p + k.value > body.len) break;
            for (body[p .. p + k.value], 0..) |t, j| {
                if (j > 0) try sig.appendSlice(sink.arena, ", ");
                try sig.appendSlice(sink.arena, valType(t));
            }
            p += k.value;
            try sig.appendSlice(sink.arena, if (half == 0) ") -> (" else ")");
        }
        try sink.addfDepth(off + start, p - start, .field, 2, "type {d}: func {s}", .{ i, sig.items });
    }
    if (p < body.len) try sink.addDepth(off + p, body.len - p, .data, 2, "remaining type entries (not decoded)");
}

fn kindName(k: u8) []const u8 {
    return switch (k) {
        0 => "function",
        1 => "table",
        2 => "memory",
        3 => "global",
        4 => "tag",
        else => "unknown kind",
    };
}

/// Import entries: module name, field name, kind, description.
/// Export entries: name, kind, index.
fn namedEntries(id: u8, body: []const u8, off: usize, sink: *Sink) !void {
    const n = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed count");
    try sink.addfDepth(off, n.len, .size, 1, "{s} count = {d}", .{ if (id == 2) "import" else "export", n.value });
    var p = n.len;
    var i: u64 = 0;
    entries: while (i < n.value) : (i += 1) {
        const start = p;
        var names: [2][]const u8 = .{ "", "" };
        const name_count: usize = if (id == 2) 2 else 1;
        for (0..name_count) |k| {
            const l = readLeb(body, p, 5) orelse break :entries;
            p += l.len;
            if (p + l.value > body.len) break :entries;
            names[k] = try core.asciiTag(sink.arena, body[p .. p + l.value]);
            p += l.value;
        }
        if (p >= body.len) break;
        const kind = body[p];
        p += 1;
        if (id == 7) {
            const idx = readLeb(body, p, 5) orelse break;
            p += idx.len;
            try sink.addfDepth(off + start, p - start, .field, 2, "export \"{s}\" = {s} {d}", .{ names[0], kindName(kind), idx.value });
            continue;
        }
        // Import descriptions: function type index, or a table/memory/global type.
        const desc_len: usize = switch (kind) {
            0, 4 => blk: {
                if (kind == 4) p += 1; // tag attribute byte
                const t = readLeb(body, p, 5) orelse break :entries;
                break :blk t.len;
            },
            1 => 1 + (limitsLen(body, p + 1) orelse break :entries),
            2 => limitsLen(body, p) orelse break :entries,
            3 => 2,
            else => break :entries,
        };
        if (p + desc_len > body.len) break;
        p += desc_len;
        try sink.addfDepth(off + start, p - start, .field, 2, "import \"{s}\".\"{s}\" ({s})", .{ names[0], names[1], kindName(kind) });
    }
    if (p < body.len) try sink.addDepth(off + p, body.len - p, .data, 2, "remaining entries (not decoded)");
}

/// Byte length of a limits structure (flag, min, optional max).
fn limitsLen(body: []const u8, p: usize) ?usize {
    if (p >= body.len) return null;
    const flag = body[p];
    const min = readUleb(body, p + 1, 64) orelse return null;
    var len = 1 + min.len;
    if (flag & 1 != 0) {
        const max = readUleb(body, p + len, 64) orelse return null;
        len += max.len;
    }
    return len;
}

fn memorySection(body: []const u8, off: usize, sink: *Sink) !void {
    const n = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed count");
    try sink.addfDepth(off, n.len, .size, 1, "memory count = {d}", .{n.value});
    var p = n.len;
    var i: u64 = 0;
    while (i < n.value and p < body.len) : (i += 1) {
        const flag = body[p];
        // Bit 2 of the flags marks a 64-bit (memory64) memory.
        const idx = if (flag & 4 != 0) " (memory64)" else "";
        const min = readUleb(body, p + 1, 64) orelse break;
        if (flag & 1 != 0) {
            const max = readUleb(body, p + 1 + min.len, 64) orelse break;
            try sink.addfDepth(off + p, 1 + min.len + max.len, .field, 2, "memory {d}{s}: {d} to {d} pages ({d} KiB to {d} KiB)", .{ i, idx, min.value, max.value, min.value *| 64, max.value *| 64 });
            p += 1 + min.len + max.len;
        } else {
            try sink.addfDepth(off + p, 1 + min.len, .field, 2, "memory {d}{s}: at least {d} pages ({d} KiB), no maximum", .{ i, idx, min.value, min.value *| 64 });
            p += 1 + min.len;
        }
    }
    if (p < body.len) try sink.addDepth(off + p, body.len - p, .data, 2, "remaining bytes");
}

fn codeSection(body: []const u8, off: usize, sink: *Sink) !void {
    const n = readLeb(body, 0, 5) orelse return sink.addDepth(off, body.len, .warning, 1, "malformed count");
    try sink.addfDepth(off, n.len, .size, 1, "function body count = {d}", .{n.value});
    var p = n.len;
    var i: u64 = 0;
    while (i < n.value) : (i += 1) {
        const size = readLeb(body, p, 5) orelse break;
        if (p + size.len + size.value > body.len) {
            try sink.addDepth(off + p, body.len - p, .warning, 2, "function body runs past the section");
            return;
        }
        try sink.addfDepth(off + p, size.len, .size, 2, "body {d} size = {d} bytes", .{ i, size.value });
        if (size.value > 0) try sink.addfDepth(off + p + size.len, size.value, .data, 3, "locals and instructions, ending with 0x0b (end){s}", .{if (body[p + size.len + size.value - 1] == 0x0b) "" else " -- MISSING end opcode"});
        p += size.len + size.value;
    }
    if (p < body.len) try sink.addDepth(off + p, body.len - p, .warning, 2, "bytes after the last function body");
}
