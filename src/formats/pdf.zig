//! PDF annotator.
//!
//! PDF (ISO 32000) is a text-and-binary hybrid:
//!
//!     %PDF-1.7                     header, then usually a comment of
//!     %....                        high bytes so tools treat it as binary
//!     1 0 obj << ... >> endobj     numbered objects; a dictionary may be
//!     4 0 obj << /Length 44 >>     followed by "stream", raw bytes, and
//!     stream ... endstream endobj  "endstream"
//!     xref                         the cross-reference table: one 20-byte
//!     0 6                          entry per object giving its byte offset
//!     0000000000 65535 f
//!     0000000009 00000 n
//!     trailer << /Root 1 0 R >>    where the document starts
//!     startxref 1234               byte offset of the xref table
//!     %%EOF
//!
//! A reader starts at the end: %%EOF, then startxref, then the xref table,
//! then jumps to objects by offset. Edited PDFs append more objects, another
//! xref, and another trailer (incremental updates). This annotator walks the
//! file front to back and checks the offsets the xref and startxref claim.

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "pdf",
    .name = "PDF document",
    .description = "header, numbered objects (dictionaries and streams), xref table, trailer, startxref, %%EOF",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 8 and std.mem.startsWith(u8, bytes, "%PDF-");
}

fn isWs(b: u8) bool {
    return b == 0 or b == '\t' or b == '\n' or b == 0x0c or b == '\r' or b == ' ';
}

fn skipWs(bytes: []const u8, pos: usize) usize {
    var p = pos;
    while (p < bytes.len and isWs(bytes[p])) p += 1;
    return p;
}

fn lineEnd(bytes: []const u8, pos: usize) usize {
    var p = pos;
    while (p < bytes.len and bytes[p] != '\n' and bytes[p] != '\r') p += 1;
    return p;
}

/// Parses an unsigned decimal at pos; returns the value and the end.
fn number(bytes: []const u8, pos: usize) ?struct { value: u64, end: usize } {
    var p = pos;
    var v: u64 = 0;
    while (p < bytes.len and std.ascii.isDigit(bytes[p]) and p - pos < 19) : (p += 1) {
        v = v * 10 + (bytes[p] - '0');
    }
    if (p == pos) return null;
    return .{ .value = v, .end = p };
}

const ObjHeader = struct { num: u64, gen: u64, end: usize };

/// Matches "N G obj" at pos.
fn objHeader(bytes: []const u8, pos: usize) ?ObjHeader {
    const n = number(bytes, pos) orelse return null;
    var p = n.end;
    if (p >= bytes.len or !isWs(bytes[p])) return null;
    p = skipWs(bytes, p);
    const g = number(bytes, p) orelse return null;
    p = g.end;
    if (p >= bytes.len or !isWs(bytes[p])) return null;
    p = skipWs(bytes, p);
    if (!std.mem.startsWith(u8, bytes[p..], "obj")) return null;
    p += 3;
    if (p < bytes.len and !isWs(bytes[p]) and bytes[p] != '<' and bytes[p] != '[' and bytes[p] != '/' and bytes[p] != '(') return null;
    return .{ .num = n.value, .gen = g.value, .end = p };
}

/// Collapses whitespace and shortens text for a label.
fn summary(arena: std.mem.Allocator, text: []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var space = false;
    for (text) |b| {
        if (isWs(b)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) try out.append(arena, ' ');
        space = false;
        try out.append(arena, core.printable(b));
        if (out.items.len >= max) {
            try out.appendSlice(arena, " ...");
            break;
        }
    }
    return out.items;
}

/// The value of "/Key <integer>" in a dictionary, unless it is an indirect
/// reference ("/Key 5 0 R"), which is reported as .indirect.
const IntValue = union(enum) { missing, indirect, value: u64 };

fn dictInt(dict: []const u8, key: []const u8) IntValue {
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, dict, from, key)) |i| {
        from = i + key.len;
        if (from < dict.len and !isWs(dict[from])) continue; // "/Length1" is another key
        const p = skipWs(dict, from);
        const a = number(dict, p) orelse return .missing;
        const q = skipWs(dict, a.end);
        if (number(dict, q)) |b| {
            const r = skipWs(dict, b.end);
            if (r < dict.len and dict[r] == 'R') return .indirect;
        }
        return .{ .value = a.value };
    }
    return .missing;
}

fn dictName(dict: []const u8, key: []const u8) ?[]const u8 {
    const i = std.mem.indexOf(u8, dict, key) orelse return null;
    var p = skipWs(dict, i + key.len);
    if (p >= dict.len or dict[p] != '/') return null;
    const start = p;
    p += 1;
    while (p < dict.len and !isWs(dict[p]) and std.mem.indexOfScalar(u8, "/<>[]()", dict[p]) == null) p += 1;
    return dict[start..p];
}

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (!detect(bytes)) {
        try sink.add(0, bytes.len, .warning, "not a PDF: expected \"%PDF-\" at the start");
        return;
    }
    var pos: usize = 0;

    const header_end = skipWs(bytes, lineEnd(bytes, 0));
    const version = try core.asciiTag(sink.arena, bytes[5..lineEnd(bytes, 0)]);
    try sink.addf(0, header_end, .magic, "header: PDF version {s}", .{version});
    pos = header_end;
    if (pos < bytes.len and bytes[pos] == '%') {
        const end = lineEnd(bytes, pos);
        var high = true;
        for (bytes[pos + 1 .. end]) |b| {
            if (b < 128) high = false;
        }
        if (high and end > pos + 1) {
            const next = skipWs(bytes, end);
            try sink.add(pos, next - pos, .padding, "comment of bytes >= 128: tells transfer tools this file is binary");
            pos = next;
        }
    }

    while (pos < bytes.len) {
        if (objHeader(bytes, pos)) |h| {
            pos = try object(bytes, pos, h, sink);
            continue;
        }
        const rest = bytes[pos..];
        if (std.mem.startsWith(u8, rest, "xref") and (rest.len == 4 or isWs(rest[4]))) {
            pos = try xrefTable(bytes, pos, sink);
        } else if (std.mem.startsWith(u8, rest, "trailer")) {
            pos = try trailer(bytes, pos, sink);
        } else if (std.mem.startsWith(u8, rest, "startxref")) {
            pos = try startxref(bytes, pos, sink);
        } else if (std.mem.startsWith(u8, rest, "%%EOF")) {
            const end = skipWs(bytes, pos + 5);
            try sink.add(pos, end - pos, .magic, "%%EOF -- end-of-file marker (readers search backwards for it)");
            pos = end;
        } else if (rest[0] == '%') {
            const end = skipWs(bytes, lineEnd(bytes, pos));
            try sink.add(pos, end - pos, .padding, "comment");
            pos = end;
        } else {
            const end = nextToken(bytes, pos + 1);
            try sink.add(pos, end - pos, .warning, "unrecognized bytes between PDF structures");
            pos = end;
        }
    }
}

/// The next line that starts an object, xref, trailer, startxref, or %%EOF.
fn nextToken(bytes: []const u8, from: usize) usize {
    var p = from;
    while (p < bytes.len) : (p += 1) {
        if (bytes[p] != '\n' and bytes[p] != '\r') continue;
        const q = skipWs(bytes, p);
        if (q >= bytes.len) return bytes.len;
        const rest = bytes[q..];
        if (objHeader(bytes, q) != null or std.mem.startsWith(u8, rest, "xref") or
            std.mem.startsWith(u8, rest, "trailer") or std.mem.startsWith(u8, rest, "startxref") or
            std.mem.startsWith(u8, rest, "%%EOF")) return q;
    }
    return bytes.len;
}

/// Annotates one object starting at `start`; returns where the next
/// structure begins.
fn object(bytes: []const u8, start: usize, h: ObjHeader, sink: *Sink) !usize {
    const body_start = skipWs(bytes, h.end);
    try sink.addf(start, body_start - start, .type_tag, "object {d} generation {d}", .{ h.num, h.gen });
    const endobj = findKeyword(bytes, body_start, bytes.len, "endobj") orelse {
        try sink.addDepth(body_start, bytes.len - body_start, .warning, 1, "object never ends: no \"endobj\"");
        return bytes.len;
    };
    const stream_kw = streamKeyword(bytes, body_start, endobj);
    const dict_end = stream_kw orelse endobj;
    if (dict_end > body_start) {
        const dict = bytes[body_start..dict_end];
        const text = try summary(sink.arena, dict, 70);
        if (dictName(dict, "/Type")) |t| {
            try sink.addfDepth(body_start, dict_end - body_start, .field, 1, "{s} {s} -- {s}", .{ t, typeHint(t), text });
        } else {
            try sink.addfDepth(body_start, dict_end - body_start, .field, 1, "{s}", .{text});
        }
    }
    var after = endobj;
    if (stream_kw) |kw| {
        after = try stream(bytes, kw, bytes[body_start..kw], sink) orelse return bytes.len;
    }
    const endobj_at = findKeyword(bytes, after, bytes.len, "endobj") orelse {
        try sink.addDepth(after, bytes.len - after, .warning, 1, "no \"endobj\" after the stream");
        return bytes.len;
    };
    if (endobj_at > after) {
        try sink.addDepth(after, endobj_at - after, .warning, 1, "unexpected bytes before endobj");
    }
    const next = skipWs(bytes, endobj_at + 6);
    try sink.addDepth(endobj_at, next - endobj_at, .type_tag, 1, "endobj");
    return next;
}

/// The offset of a "stream" keyword (followed by CRLF or LF) between from and
/// limit, if any, outside strings and comments.
fn streamKeyword(bytes: []const u8, from: usize, limit: usize) ?usize {
    const i = findKeyword(bytes, from, limit, "stream") orelse return null;
    const p = i + 6;
    if (p < bytes.len and (bytes[p] == '\n' or bytes[p] == '\r')) return i;
    return null;
}

/// Finds `kw` as a whole keyword between from and limit, skipping literal
/// strings (with nesting and escapes), hex strings, comments, and names, so
/// "(endobj)" inside a string is not taken for the keyword.
fn findKeyword(bytes: []const u8, from: usize, limit: usize, kw: []const u8) ?usize {
    var p = from;
    while (p < limit) {
        const b = bytes[p];
        switch (b) {
            '(' => {
                var depth: usize = 1;
                p += 1;
                while (p < limit and depth > 0) : (p += 1) {
                    switch (bytes[p]) {
                        '\\' => p += 1,
                        '(' => depth += 1,
                        ')' => depth -= 1,
                        else => {},
                    }
                }
            },
            '<' => {
                if (p + 1 < limit and bytes[p + 1] == '<') {
                    p += 2;
                } else {
                    p = (std.mem.indexOfScalarPos(u8, bytes[0..limit], p, '>') orelse limit) + 1;
                }
            },
            '%' => p = lineEnd(bytes[0..limit], p),
            '/' => {
                p += 1;
                while (p < limit and !isWs(bytes[p]) and std.mem.indexOfScalar(u8, "/<>[]()%{}", bytes[p]) == null) p += 1;
            },
            else => {
                if (std.ascii.isAlphabetic(b)) {
                    const start = p;
                    while (p < limit and std.ascii.isAlphabetic(bytes[p])) p += 1;
                    if (std.mem.eql(u8, bytes[start..p], kw)) return start;
                } else p += 1;
            },
        }
    }
    return null;
}

/// Annotates "stream" EOL data EOL? "endstream"; returns the offset after
/// endstream and its whitespace, or null when it never ends.
fn stream(bytes: []const u8, kw: usize, dict: []const u8, sink: *Sink) !?usize {
    var data_start = kw + 6;
    if (data_start < bytes.len and bytes[data_start] == '\r') data_start += 1;
    if (data_start < bytes.len and bytes[data_start] == '\n') data_start += 1;
    try sink.addDepth(kw, data_start - kw, .type_tag, 1, "stream keyword (data starts after its end of line)");

    const length = dictInt(dict, "/Length");
    var data_end: ?usize = null;
    var verdict: []const u8 = "";
    switch (length) {
        .value => |n| {
            if (n <= bytes.len - data_start) {
                const after = skipWs(bytes, data_start + n);
                if (std.mem.startsWith(u8, bytes[after..], "endstream")) {
                    data_end = data_start + n;
                    verdict = "checks out";
                }
            }
            if (data_end == null) verdict = try std.fmt.allocPrint(sink.arena, "MISMATCH: /Length is {d}", .{n});
        },
        .indirect => verdict = "given by an indirect object",
        .missing => verdict = "MISSING: no /Length",
    }
    if (data_end == null) {
        const es = std.mem.indexOfPos(u8, bytes, data_start, "endstream") orelse {
            try sink.addDepth(data_start, bytes.len - data_start, .warning, 1, "stream never ends: no \"endstream\"");
            return null;
        };
        var e = es;
        if (e > data_start and bytes[e - 1] == '\n') e -= 1;
        if (e > data_start and bytes[e - 1] == '\r') e -= 1;
        data_end = e;
    }
    const end = data_end.?;
    const filter = try dictFilter(sink.arena, dict);
    const kind: core.Kind = if (std.mem.startsWith(u8, verdict, "MIS")) .warning else .data;
    try sink.addfDepth(data_start, end - data_start, kind, 2, "stream data: {d} bytes, /Filter {s}, /Length {s}", .{ end - data_start, filter, verdict });
    const es = std.mem.indexOfPos(u8, bytes, end, "endstream").?;
    if (es > end) try sink.addDepth(end, es - end, .padding, 2, "end of line before endstream");
    const next = skipWs(bytes, es + 9);
    try sink.addDepth(es, next - es, .type_tag, 1, "endstream");
    return next;
}

/// The /Filter entry: a name, an array of names, "none (raw)" when absent,
/// or "(not decoded)" for anything else, such as an indirect reference.
fn dictFilter(arena: std.mem.Allocator, dict: []const u8) ![]const u8 {
    const i = std.mem.indexOf(u8, dict, "/Filter") orelse return "none (raw)";
    const p = skipWs(dict, i + 7);
    if (p >= dict.len) return "(not decoded)";
    if (dict[p] == '/') return dictName(dict, "/Filter") orelse "(not decoded)";
    if (dict[p] != '[') return "(not decoded)";
    const end = std.mem.indexOfScalarPos(u8, dict, p, ']') orelse return "(not decoded)";
    return summary(arena, dict[p .. end + 1], 60);
}

fn typeHint(t: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ "/Catalog", "(the document root)" },
        .{ "/Pages", "(page tree node)" },
        .{ "/Page", "(one page)" },
        .{ "/Font", "(font)" },
        .{ "/XObject", "(image or form)" },
        .{ "/XRef", "(cross-reference stream, PDF 1.5+)" },
        .{ "/ObjStm", "(object stream: compressed objects)" },
        .{ "/Metadata", "(XMP metadata)" },
        .{ "/Annot", "(annotation)" },
        .{ "/Outlines", "(bookmarks)" },
    });
    return map.get(t) orelse "";
}

fn xrefTable(bytes: []const u8, start: usize, sink: *Sink) !usize {
    var pos = skipWs(bytes, start + 4);
    try sink.add(start, pos - start, .type_tag, "xref -- cross-reference table: where each object starts");
    while (number(bytes, pos)) |first| {
        var p = first.end;
        if (p >= bytes.len or bytes[p] != ' ') break;
        const count = number(bytes, p + 1) orelse break;
        p = skipWs(bytes, count.end);
        try sink.addfDepth(pos, p - pos, .size, 1, "subsection: {d} entries for objects {d}..{d}", .{ count.value, first.value, (first.value +| count.value) -| 1 });
        pos = p;
        var i: u64 = 0;
        while (i < count.value) : (i += 1) {
            if (bytes.len - pos < 20) {
                try sink.addDepth(pos, bytes.len - pos, .warning, 2, "truncated xref entry (each is exactly 20 bytes)");
                return bytes.len;
            }
            const e = bytes[pos .. pos + 20];
            const off = number(e, 0);
            const gen = number(e, 11);
            const num = first.value +| i;
            if (off == null or gen == null or (e[17] != 'n' and e[17] != 'f')) {
                try sink.addDepth(pos, 20, .warning, 2, "malformed xref entry (expected \"oooooooooo ggggg n\" + 2-byte end of line)");
            } else if (e[17] == 'f') {
                try sink.addfDepth(pos, 20, .field, 2, "object {d}: free (next free object {d}, generation {d})", .{ num, off.?.value, gen.?.value });
            } else {
                const target = off.?.value;
                const ok = target < bytes.len and if (objHeader(bytes, @intCast(target))) |h| h.num == num and h.gen == gen.?.value else false;
                if (ok) {
                    try sink.addfDepth(pos, 20, .field, 2, "object {d}: in use at offset {d} (checks out)", .{ num, target });
                } else {
                    try sink.addfDepth(pos, 20, .warning, 2, "object {d}: offset {d} -- MISMATCH, \"{d} {d} obj\" is not there", .{ num, target, num, gen.?.value });
                }
            }
            pos += 20;
        }
        pos = skipWs(bytes, pos);
    }
    return pos;
}

fn trailer(bytes: []const u8, start: usize, sink: *Sink) !usize {
    const body = skipWs(bytes, start + 7);
    try sink.add(start, body - start, .type_tag, "trailer -- where to start reading");
    const end = std.mem.indexOfPos(u8, bytes, body, "startxref") orelse bytes.len;
    if (end > body) {
        const dict = bytes[body..end];
        const text = try summary(sink.arena, dict, 70);
        const size = dictInt(dict, "/Size");
        switch (size) {
            .value => |n| try sink.addfDepth(body, end - body, .field, 1, "{s} (/Size {d}: object numbers run 0..{d})", .{ text, n, n -| 1 }),
            else => try sink.addfDepth(body, end - body, .field, 1, "{s}", .{text}),
        }
    }
    return end;
}

fn startxref(bytes: []const u8, start: usize, sink: *Sink) !usize {
    const num_at = skipWs(bytes, start + 9);
    try sink.add(start, num_at - start, .type_tag, "startxref");
    const n = number(bytes, num_at) orelse {
        try sink.addDepth(num_at, 0, .warning, 1, "startxref without a number");
        return num_at;
    };
    const next = skipWs(bytes, n.end);
    const target = n.value;
    if (target < bytes.len and std.mem.startsWith(u8, bytes[@intCast(target)..], "xref")) {
        try sink.addfDepth(num_at, next - num_at, .field, 1, "xref offset = {d} (points at the xref table)", .{target});
    } else if (target < bytes.len and objHeader(bytes, @intCast(target)) != null) {
        try sink.addfDepth(num_at, next - num_at, .field, 1, "xref offset = {d} (points at an object: a cross-reference stream)", .{target});
    } else {
        try sink.addfDepth(num_at, next - num_at, .warning, 1, "xref offset = {d} -- MISMATCH, no xref table or stream there", .{target});
    }
    return next;
}
