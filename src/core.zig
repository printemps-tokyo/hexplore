//! Core annotation model shared by all format parsers.
//!
//! A parser walks the raw bytes of a file and emits `Region`s: labeled,
//! categorized byte ranges. The renderer then prints a hex dump where every
//! region is colored by its `Kind` and captioned with its label, so the dump
//! reads as the anatomy of the file rather than a wall of bytes.

const std = @import("std");

/// Semantic category of a byte range. Drives the color in the dump.
pub const Kind = enum {
    /// Magic bytes / file signature.
    magic,
    /// A length or size field.
    size,
    /// A type tag, chunk id, or block introducer.
    type_tag,
    /// A decoded scalar field (width, sample rate, flags, ...).
    field,
    /// Payload bytes (pixel data, samples, compressed streams, ...).
    data,
    /// Checksum / CRC bytes.
    checksum,
    /// Alignment padding / terminators.
    padding,
    /// Something suspicious or malformed worth flagging.
    warning,
};

/// A labeled, categorized range of bytes in the input file.
pub const Region = struct {
    offset: usize,
    len: usize,
    kind: Kind,
    label: []const u8,
    /// Nesting depth, used to indent labels (chunk -> field).
    depth: u8 = 0,
};

/// Collects regions during a parse. Labels are allocated from an arena owned
/// by the caller, so parsers can format labels freely without cleanup code.
pub const Sink = struct {
    arena: std.mem.Allocator,
    regions: std.ArrayList(Region) = .empty,

    pub fn init(arena: std.mem.Allocator) Sink {
        return .{ .arena = arena };
    }

    /// Add a region with a static label.
    pub fn add(self: *Sink, offset: usize, len: usize, kind: Kind, label: []const u8) !void {
        try self.regions.append(self.arena, .{
            .offset = offset,
            .len = len,
            .kind = kind,
            .label = label,
        });
    }

    /// Add a region with a static label at a given nesting depth.
    pub fn addDepth(self: *Sink, offset: usize, len: usize, kind: Kind, depth: u8, label: []const u8) !void {
        try self.regions.append(self.arena, .{
            .offset = offset,
            .len = len,
            .kind = kind,
            .label = label,
            .depth = depth,
        });
    }

    /// Add a region with a formatted label.
    pub fn addf(
        self: *Sink,
        offset: usize,
        len: usize,
        kind: Kind,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const label = try std.fmt.allocPrint(self.arena, fmt, args);
        try self.add(offset, len, kind, label);
    }

    /// Add a formatted-label region at a given nesting depth.
    pub fn addfDepth(
        self: *Sink,
        offset: usize,
        len: usize,
        kind: Kind,
        depth: u8,
        comptime fmt: []const u8,
        args: anytype,
    ) !void {
        const label = try std.fmt.allocPrint(self.arena, fmt, args);
        try self.addDepth(offset, len, kind, depth, label);
    }
};

/// A format parser plugin. Adding a new format = one new file exporting a
/// `def: FormatDef` plus one entry in the registry in `root.zig`.
pub const FormatDef = struct {
    /// Short id usable with `--format`.
    id: []const u8,
    /// Human readable name printed in the header.
    name: []const u8,
    /// One-line description of the format, printed under the header.
    description: []const u8,
    /// Returns true when `bytes` look like this format (magic sniffing).
    detect: *const fn (bytes: []const u8) bool,
    /// Emit regions covering the file. Must not assume the file is valid:
    /// on truncated or corrupt input, emit what was understood plus a
    /// `.warning` region, and return normally whenever possible.
    parse: *const fn (bytes: []const u8, sink: *Sink) anyerror!void,
};

/// Render a byte as printable ASCII or '.' for the ASCII gutter.
pub fn printable(b: u8) u8 {
    return if (b >= 0x20 and b <= 0x7e) b else '.';
}

/// Sanitize a short binary tag (chunk id etc.) for display.
pub fn asciiTag(arena: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try arena.alloc(u8, bytes.len);
    for (bytes, 0..) |b, i| out[i] = printable(b);
    return out;
}
