//! ELF (Executable and Linkable Format) annotator.
//!
//! An ELF file starts with a fixed header (e_ident, then fields whose sizes
//! depend on 32/64-bit class and whose byte order is given by e_ident[5]).
//! The header points to two tables:
//!
//!     program headers  segments: what the loader maps into memory
//!     section headers  sections: what the linker and debugger see
//!
//! Segments and sections are two views of the same bytes. This annotator
//! labels the header, both tables entry by entry, and the file bytes of each
//! section (named through the section-name string table, e_shstrndx).

const std = @import("std");
const core = @import("../core.zig");
const Sink = core.Sink;

pub const def = core.FormatDef{
    .id = "elf",
    .name = "ELF executable / object",
    .description = "ELF header, program headers (segments), section contents, section headers",
    .detect = detect,
    .parse = parse,
};

fn detect(bytes: []const u8) bool {
    return bytes.len >= 16 and std.mem.eql(u8, bytes[0..4], "\x7fELF");
}

const Header = struct {
    is64: bool,
    endian: std.builtin.Endian,
    phoff: u64 = 0,
    shoff: u64 = 0,
    phentsize: u16 = 0,
    phnum: u16 = 0,
    shentsize: u16 = 0,
    shnum: u16 = 0,
    shstrndx: u16 = 0,
};

/// A labeled range to emit later; ELF parts are emitted in file order.
const Part = struct {
    offset: u64,
    len: u64,
    kind: core.Kind,
    depth: u8,
    label: []const u8,
};

const Reader = struct {
    bytes: []const u8,
    endian: std.builtin.Endian,

    fn int(self: Reader, comptime T: type, off: u64) ?T {
        const n = @sizeOf(T);
        if (off > self.bytes.len or self.bytes.len - off < n) return null;
        const o: usize = @intCast(off);
        return std.mem.readInt(T, self.bytes[o..][0..n], self.endian);
    }

    /// A word: u64 in 64-bit files, u32 widened otherwise.
    fn word(self: Reader, is64: bool, off: u64) ?u64 {
        return if (is64) self.int(u64, off) else @as(?u64, if (self.int(u32, off)) |v| v else null);
    }
};

fn parse(bytes: []const u8, sink: *Sink) anyerror!void {
    if (!detect(bytes)) {
        try sink.add(0, bytes.len, .warning, "not ELF: expected \\x7f 'ELF' and a 16-byte e_ident");
        return;
    }
    const class = bytes[4];
    const data = bytes[5];
    if ((class != 1 and class != 2) or (data != 1 and data != 2)) {
        try sink.add(0, 4, .magic, "magic \\x7f 'ELF'");
        try sink.addf(4, 2, .warning, "unknown class {d} or data encoding {d}; stopping", .{ class, data });
        return;
    }
    var h = Header{ .is64 = class == 2, .endian = if (data == 1) .little else .big };
    const r = Reader{ .bytes = bytes, .endian = h.endian };

    try sink.add(0, 4, .magic, "magic \\x7f 'ELF'");
    try sink.addf(4, 1, .field, "class = {d} ({s})", .{ class, if (h.is64) "64-bit" else "32-bit" });
    try sink.addf(5, 1, .field, "data = {d} ({s})", .{ data, if (data == 1) "little-endian" else "big-endian" });
    try sink.addf(6, 1, .field, "ident version = {d}", .{bytes[6]});
    try sink.addf(7, 1, .field, "OS/ABI = {d} ({s})", .{ bytes[7], osAbi(bytes[7]) });
    try sink.addf(8, 1, .field, "ABI version = {d}", .{bytes[8]});
    try sink.add(9, 7, .padding, "e_ident padding");

    const ehsize: u64 = if (h.is64) 64 else 52;
    if (bytes.len < ehsize) {
        try sink.add(16, bytes.len - 16, .warning, "truncated ELF header");
        return;
    }
    const e_type = r.int(u16, 16).?;
    const machine = r.int(u16, 18).?;
    try sink.addf(16, 2, .field, "type = {d} ({s})", .{ e_type, typeName(e_type) });
    try sink.addf(18, 2, .field, "machine = {d} ({s})", .{ machine, machineName(machine) });
    try sink.addf(20, 4, .field, "version = {d}", .{r.int(u32, 20).?});
    const ws: u64 = if (h.is64) 8 else 4;
    var off: u64 = 24;
    try sink.addf(off, ws, .field, "entry point = 0x{x}", .{r.word(h.is64, off).?});
    off += ws;
    h.phoff = r.word(h.is64, off).?;
    try sink.addf(off, ws, .field, "program header table offset = {d}", .{h.phoff});
    off += ws;
    h.shoff = r.word(h.is64, off).?;
    try sink.addf(off, ws, .field, "section header table offset = {d}", .{h.shoff});
    off += ws;
    try sink.addf(off, 4, .field, "flags = 0x{x}", .{r.int(u32, off).?});
    off += 4;
    try sink.addf(off, 2, .size, "ELF header size = {d}", .{r.int(u16, off).?});
    h.phentsize = r.int(u16, off + 2).?;
    h.phnum = r.int(u16, off + 4).?;
    h.shentsize = r.int(u16, off + 6).?;
    h.shnum = r.int(u16, off + 8).?;
    h.shstrndx = r.int(u16, off + 10).?;
    try sink.addf(off + 2, 2, .size, "program header entry size = {d}", .{h.phentsize});
    try sink.addf(off + 4, 2, .size, "program header count = {d}", .{h.phnum});
    try sink.addf(off + 6, 2, .size, "section header entry size = {d}", .{h.shentsize});
    try sink.addf(off + 8, 2, .size, "section header count = {d}", .{h.shnum});
    try sink.addf(off + 10, 2, .field, "section-name string table index = {d}", .{h.shstrndx});

    // Extended numbering (gABI): with more than 0xff00 sections, e_shnum is 0
    // and the real count is sh_size of section header 0; an e_shstrndx of
    // SHN_XINDEX (0xffff) means the real index is in its sh_link.
    if ((h.shnum == 0 or h.shstrndx == 0xffff) and h.shoff != 0 and h.shentsize >= (if (h.is64) @as(u16, 64) else 40)) {
        const size_off: u64 = if (h.is64) 32 else 20;
        const link_off: u64 = if (h.is64) 40 else 24;
        if (h.shnum == 0) {
            if (r.word(h.is64, h.shoff +| size_off)) |n| {
                const room = if (h.shoff < bytes.len) (bytes.len - h.shoff) / h.shentsize else 0;
                h.shnum = @intCast(@min(n, room, 0xffff));
                try sink.addf(off + 12, 0, .field, "(extended numbering: {d} sections, count taken from section header 0)", .{n});
            }
        }
        if (h.shstrndx == 0xffff) {
            if (r.int(u32, h.shoff +| link_off)) |link| h.shstrndx = @intCast(@min(link, 0xffff));
        }
    }

    var parts: std.ArrayList(Part) = .empty;
    try programHeaders(r, h, sink, &parts);
    try sections(r, h, sink, &parts);

    std.mem.sort(Part, parts.items, {}, struct {
        fn lessThan(_: void, a: Part, b: Part) bool {
            return a.offset < b.offset or (a.offset == b.offset and a.depth < b.depth);
        }
    }.lessThan);
    var cursor: u64 = ehsize;
    for (parts.items) |p| {
        if (p.len == 0) {
            // A note about something missing: show it in order, inside the file.
            const at: usize = @intCast(@min(@max(p.offset, cursor), bytes.len));
            try sink.addDepth(at, 0, p.kind, p.depth, p.label);
            cursor = at;
            continue;
        }
        if (p.offset < cursor) continue; // overlaps something already shown
        if (p.offset > cursor and p.offset <= bytes.len) {
            const gap = bytes[@intCast(cursor)..@intCast(p.offset)];
            if (std.mem.allEqual(u8, gap, 0)) {
                try sink.addf(@intCast(cursor), gap.len, .padding, "zero padding ({d} bytes, keeps the next part aligned)", .{gap.len});
            }
        }
        if (p.offset +| p.len > bytes.len) {
            const at: usize = @intCast(@min(p.offset, bytes.len));
            try sink.addfDepth(at, 0, .warning, p.depth, "{s} -- runs past end of file", .{p.label});
            cursor = at;
            continue;
        }
        try sink.addDepth(@intCast(p.offset), @intCast(p.len), p.kind, p.depth, p.label);
        cursor = p.offset + p.len;
    }
}

fn programHeaders(r: Reader, h: Header, sink: *Sink, parts: *std.ArrayList(Part)) !void {
    if (h.phnum == 0) return;
    const need: u16 = if (h.is64) 56 else 32;
    if (h.phentsize < need) {
        try parts.append(sink.arena, .{ .offset = h.phoff, .len = 0, .kind = .warning, .depth = 0, .label = "program header entry size too small" });
        return;
    }
    for (0..h.phnum) |i| {
        const e = h.phoff +| @as(u64, h.phentsize) *| i;
        const p_type = r.int(u32, e) orelse break;
        var flags: u32 = undefined;
        var offset: u64 = undefined;
        var vaddr: u64 = undefined;
        var filesz: u64 = undefined;
        var memsz: u64 = undefined;
        if (h.is64) {
            flags = r.int(u32, e +| 4) orelse break;
            offset = r.int(u64, e +| 8) orelse break;
            vaddr = r.int(u64, e +| 16) orelse break;
            filesz = r.int(u64, e +| 32) orelse break;
            memsz = r.int(u64, e +| 40) orelse break;
        } else {
            offset = r.int(u32, e +| 4) orelse break;
            vaddr = r.int(u32, e +| 8) orelse break;
            filesz = r.int(u32, e +| 16) orelse break;
            memsz = r.int(u32, e +| 20) orelse break;
            flags = r.int(u32, e +| 24) orelse break;
        }
        const label = try std.fmt.allocPrint(sink.arena, "program header {d}: {s} {c}{c}{c}, file 0x{x}+{d} -> memory 0x{x}+{d}", .{
            i,                                         segmentType(p_type),
            @as(u8, if (flags & 4 != 0) 'r' else '-'), @as(u8, if (flags & 2 != 0) 'w' else '-'),
            @as(u8, if (flags & 1 != 0) 'x' else '-'), offset,
            filesz,                                    vaddr,
            memsz,
        });
        try parts.append(sink.arena, .{ .offset = e, .len = h.phentsize, .kind = .field, .depth = 1, .label = label });
    }
}

fn sections(r: Reader, h: Header, sink: *Sink, parts: *std.ArrayList(Part)) !void {
    if (h.shnum == 0) return;
    const need: u16 = if (h.is64) 64 else 40;
    if (h.shentsize < need) {
        try parts.append(sink.arena, .{ .offset = h.shoff, .len = 0, .kind = .warning, .depth = 0, .label = "section header entry size too small" });
        return;
    }
    const Sec = struct { name: u32, typ: u32, flags: u64, offset: u64, size: u64 };
    const read = struct {
        fn at(rr: Reader, hh: Header, i: u64) ?Sec {
            const e = hh.shoff +| @as(u64, hh.shentsize) *| i;
            if (hh.is64) return .{
                .name = rr.int(u32, e) orelse return null,
                .typ = rr.int(u32, e +| 4) orelse return null,
                .flags = rr.int(u64, e +| 8) orelse return null,
                .offset = rr.int(u64, e +| 24) orelse return null,
                .size = rr.int(u64, e +| 32) orelse return null,
            };
            return .{
                .name = rr.int(u32, e) orelse return null,
                .typ = rr.int(u32, e +| 4) orelse return null,
                .flags = rr.int(u32, e +| 8) orelse return null,
                .offset = rr.int(u32, e +| 16) orelse return null,
                .size = rr.int(u32, e +| 20) orelse return null,
            };
        }
    }.at;

    var strtab: []const u8 = "";
    if (h.shstrndx < h.shnum) {
        if (read(r, h, h.shstrndx)) |s| {
            if (s.offset <= r.bytes.len and r.bytes.len - s.offset >= s.size) {
                strtab = r.bytes[@intCast(s.offset)..@intCast(s.offset + s.size)];
            }
        }
    }
    for (0..h.shnum) |i| {
        const s = read(r, h, i) orelse {
            try parts.append(sink.arena, .{ .offset = h.shoff +| @as(u64, h.shentsize) *| i, .len = 0, .kind = .warning, .depth = 1, .label = "section header runs past end of file" });
            break;
        };
        const name = sectionName(strtab, s.name);
        const header_label = try std.fmt.allocPrint(sink.arena, "section header {d}: \"{s}\" {s}, file 0x{x}+{d}", .{ i, name, sectionType(s.typ), s.offset, s.size });
        try parts.append(sink.arena, .{ .offset = h.shoff +| @as(u64, h.shentsize) *| i, .len = h.shentsize, .kind = .field, .depth = 1, .label = header_label });
        // NOBITS (.bss) takes no file space; the null section has none either.
        if (s.typ == 8 or s.typ == 0 or s.size == 0) continue;
        const data_label = try std.fmt.allocPrint(sink.arena, "section \"{s}\" ({s}{s}): {d} bytes", .{ name, sectionType(s.typ), sectionHint(name), s.size });
        try parts.append(sink.arena, .{ .offset = s.offset, .len = s.size, .kind = if (s.typ == 3) .field else .data, .depth = 0, .label = data_label });
    }
}

fn sectionName(strtab: []const u8, off: u32) []const u8 {
    if (off >= strtab.len) return "?";
    const rest = strtab[off..];
    const end = std.mem.indexOfScalar(u8, rest, 0) orelse rest.len;
    return rest[0..end];
}

fn sectionHint(name: []const u8) []const u8 {
    const map = std.StaticStringMap([]const u8).initComptime(.{
        .{ ".text", ", machine code" },
        .{ ".data", ", initialized writable data" },
        .{ ".rodata", ", read-only data" },
        .{ ".shstrtab", ", section names" },
        .{ ".strtab", ", symbol names" },
        .{ ".symtab", ", symbol table" },
        .{ ".dynsym", ", dynamic symbols" },
        .{ ".dynstr", ", dynamic symbol names" },
        .{ ".interp", ", path of the dynamic loader" },
        .{ ".dynamic", ", dynamic linking info" },
        .{ ".comment", ", compiler version strings" },
        .{ ".eh_frame", ", unwind tables" },
        .{ ".note.gnu.build-id", ", unique build id" },
    });
    return map.get(name) orelse "";
}

fn sectionType(t: u32) []const u8 {
    return switch (t) {
        0 => "NULL",
        1 => "PROGBITS",
        2 => "SYMTAB",
        3 => "STRTAB",
        4 => "RELA",
        5 => "HASH",
        6 => "DYNAMIC",
        7 => "NOTE",
        8 => "NOBITS",
        9 => "REL",
        11 => "DYNSYM",
        14 => "INIT_ARRAY",
        15 => "FINI_ARRAY",
        0x6ffffff6 => "GNU_HASH",
        0x6fffffff => "VERSYM",
        0x6ffffffe => "VERNEED",
        else => "other",
    };
}

fn segmentType(t: u32) []const u8 {
    return switch (t) {
        0 => "NULL",
        1 => "LOAD",
        2 => "DYNAMIC",
        3 => "INTERP",
        4 => "NOTE",
        6 => "PHDR",
        7 => "TLS",
        0x6474e550 => "GNU_EH_FRAME",
        0x6474e551 => "GNU_STACK",
        0x6474e552 => "GNU_RELRO",
        0x6474e553 => "GNU_PROPERTY",
        else => "other",
    };
}

fn typeName(t: u16) []const u8 {
    return switch (t) {
        0 => "none",
        1 => "relocatable object (.o)",
        2 => "executable",
        3 => "shared object or position-independent executable",
        4 => "core dump",
        else => "other",
    };
}

fn machineName(m: u16) []const u8 {
    return switch (m) {
        3 => "x86",
        8 => "MIPS",
        20 => "PowerPC",
        21 => "PowerPC64",
        40 => "ARM",
        62 => "x86-64",
        183 => "AArch64",
        243 => "RISC-V",
        247 => "BPF",
        258 => "LoongArch",
        else => "other",
    };
}

fn osAbi(a: u8) []const u8 {
    return switch (a) {
        0 => "System V",
        3 => "Linux (GNU)",
        9 => "FreeBSD",
        12 => "OpenBSD",
        else => "other",
    };
}
