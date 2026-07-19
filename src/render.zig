//! Annotated hex dump renderer.
//!
//! Takes the raw file bytes plus the list of `Region`s a parser emitted and
//! prints the classic `offset | hex | ascii` dump with a fourth column: the
//! label of the region those bytes belong to. Bytes are colored by region
//! kind. Gaps between regions are rendered too, flagged as unannotated, so
//! the dump always accounts for every byte of the file.

const std = @import("std");
const core = @import("core.zig");

pub const Options = struct {
    color: bool = true,
    /// When false, long payload regions are elided after a few lines.
    full: bool = false,
    /// Bytes per line.
    width: usize = 16,
    /// Max payload bytes shown for a `.data` region when `full` is false.
    data_preview: usize = 48,
};

const Ansi = struct {
    const reset = "\x1b[0m";
    const dim = "\x1b[2m";
    const bold = "\x1b[1m";
    const cyan = "\x1b[36m";
    const yellow = "\x1b[33m";
    const green = "\x1b[32m";
    const magenta = "\x1b[35m";
    const blue = "\x1b[34m";
    const red = "\x1b[31m";
    const white = "\x1b[37m";
};

fn kindColor(kind: core.Kind) []const u8 {
    return switch (kind) {
        .magic => Ansi.bold ++ Ansi.cyan,
        .size => Ansi.yellow,
        .type_tag => Ansi.bold ++ Ansi.green,
        .field => Ansi.white,
        .data => Ansi.dim,
        .checksum => Ansi.magenta,
        .padding => Ansi.dim ++ Ansi.blue,
        .warning => Ansi.bold ++ Ansi.red,
    };
}

pub fn render(
    w: *std.Io.Writer,
    bytes: []const u8,
    regions: []const core.Region,
    opts: Options,
) !void {
    var cursor: usize = 0;
    for (regions) |region| {
        // Cover any gap the parser skipped.
        if (region.offset > cursor) {
            const gap = core.Region{
                .offset = cursor,
                .len = region.offset - cursor,
                .kind = .warning,
                .label = "(unannotated bytes)",
            };
            try renderRegion(w, bytes, gap, opts);
        }
        try renderRegion(w, bytes, region, opts);
        const end = region.offset + region.len;
        if (end > cursor) cursor = end;
    }
    if (cursor < bytes.len) {
        const tail = core.Region{
            .offset = cursor,
            .len = bytes.len - cursor,
            .kind = .warning,
            .label = "(trailing bytes after parsed structure)",
        };
        try renderRegion(w, bytes, tail, opts);
    }
}

fn renderRegion(
    w: *std.Io.Writer,
    bytes: []const u8,
    region: core.Region,
    opts: Options,
) !void {
    const end = @min(region.offset + region.len, bytes.len);
    if (region.offset >= bytes.len or region.len == 0) {
        // Zero-length note (e.g. a warning about truncation at EOF).
        try renderLine(w, bytes[0..0], region.offset, region, true, opts);
        return;
    }

    const slice = bytes[region.offset..end];
    const truncate = !opts.full and region.kind == .data and slice.len > opts.data_preview + opts.width;
    const shown = if (truncate) slice[0..opts.data_preview] else slice;

    var line_start: usize = 0;
    var first = true;
    while (line_start < shown.len) : (line_start += opts.width) {
        const line_end = @min(line_start + opts.width, shown.len);
        try renderLine(w, shown[line_start..line_end], region.offset + line_start, region, first, opts);
        first = false;
    }
    if (truncate) {
        const hidden = slice.len - shown.len;
        if (opts.color) try w.writeAll(Ansi.dim);
        try w.print("          ... {d} more bytes ({d} total) -- use --full to show all ...\n", .{ hidden, slice.len });
        if (opts.color) try w.writeAll(Ansi.reset);
    }
}

fn renderLine(
    w: *std.Io.Writer,
    line: []const u8,
    offset: usize,
    region: core.Region,
    show_label: bool,
    opts: Options,
) !void {
    // Offset column.
    if (opts.color) try w.writeAll(Ansi.dim);
    try w.print("{x:0>8}", .{offset});
    if (opts.color) try w.writeAll(Ansi.reset);
    try w.writeAll("  ");

    // Hex column, padded to a fixed width so ASCII and labels line up.
    if (opts.color) try w.writeAll(kindColor(region.kind));
    for (line, 0..) |b, i| {
        if (i != 0) try w.writeByte(' ');
        try w.print("{x:0>2}", .{b});
    }
    if (opts.color) try w.writeAll(Ansi.reset);
    var pad = opts.width * 3 - 1;
    if (line.len > 0) pad -= line.len * 3 - 1;
    try w.splatByteAll(' ', pad);

    // ASCII gutter.
    try w.writeAll("  ");
    if (opts.color) try w.writeAll(Ansi.dim);
    for (line) |b| try w.writeByte(core.printable(b));
    if (opts.color) try w.writeAll(Ansi.reset);
    try w.splatByteAll(' ', opts.width - line.len);

    // Label column.
    try w.writeAll("  ");
    if (show_label) {
        try w.splatByteAll(' ', @as(usize, region.depth) * 2);
        if (opts.color) try w.writeAll(kindColor(region.kind));
        try w.writeAll(region.label);
        if (opts.color) try w.writeAll(Ansi.reset);
    }
    try w.writeByte('\n');
}
