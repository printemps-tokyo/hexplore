//! hexplore — an annotated hex dump that teaches binary file formats.
//!
//! `hexplore image.png` prints a hex dump where every byte range is labeled
//! and colored: signature, chunk lengths, decoded fields, CRCs... so the
//! dump reads as the anatomy of the file. Read-only, offline, no TUI.

const std = @import("std");
const Io = std.Io;
const hexplore = @import("hexplore");
const core = hexplore.core;
const render = hexplore.render;

const version = "0.2.0";

const usage =
    \\hexplore — annotated hex dump for well-known binary formats
    \\
    \\Usage: hexplore [options] <file>
    \\
    \\Options:
    \\  -f, --format <id>   force a format instead of magic-byte detection
    \\      --list          list supported formats
    \\      --full          show all payload bytes (long data is elided by default)
    \\      --no-color      disable ANSI colors (also honored: NO_COLOR env var)
    \\  -h, --help          show this help
    \\  -V, --version       show version
    \\
    \\Unknown formats fall back to a plain hex dump.
    \\
;

const max_file_size = 256 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    var stdout_buf: [8192]u8 = undefined;
    var stdout_writer: Io.File.Writer = .init(.stdout(), io, &stdout_buf);
    const out = &stdout_writer.interface;

    var stderr_buf: [512]u8 = undefined;
    var stderr_writer: Io.File.Writer = .init(.stderr(), io, &stderr_buf);
    const err_out = &stderr_writer.interface;

    const args = try init.minimal.args.toSlice(arena);

    var path: ?[]const u8 = null;
    var forced_format: ?[]const u8 = null;
    const is_tty = Io.File.stdout().isTty(io) catch false;
    var opts = render.Options{
        .color = is_tty and init.environ_map.get("NO_COLOR") == null,
    };

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try out.writeAll(usage);
            try out.flush();
            return;
        } else if (std.mem.eql(u8, arg, "-V") or std.mem.eql(u8, arg, "--version")) {
            try out.print("hexplore {s}\n", .{version});
            try out.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--list")) {
            for (hexplore.formats) |f| {
                try out.print("{s:<6} {s}\n       {s}\n", .{ f.id, f.name, f.description });
            }
            try out.flush();
            return;
        } else if (std.mem.eql(u8, arg, "--full")) {
            opts.full = true;
        } else if (std.mem.eql(u8, arg, "--no-color")) {
            opts.color = false;
        } else if (std.mem.eql(u8, arg, "-f") or std.mem.eql(u8, arg, "--format")) {
            i += 1;
            if (i >= args.len) return fail(err_out, "missing value for {s}", .{arg});
            forced_format = args[i];
        } else if (std.mem.startsWith(u8, arg, "-") and arg.len > 1) {
            return fail(err_out, "unknown option: {s} (try --help)", .{arg});
        } else {
            if (path != null) return fail(err_out, "only one file at a time (got \"{s}\" and \"{s}\")", .{ path.?, arg });
            path = arg;
        }
    }

    const file_path = path orelse {
        try err_out.writeAll(usage);
        try err_out.flush();
        std.process.exit(2);
    };

    const bytes = Io.Dir.cwd().readFileAlloc(io, file_path, arena, .limited(max_file_size)) catch |e| {
        return fail(err_out, "cannot read \"{s}\": {t}", .{ file_path, e });
    };

    const chosen: ?core.FormatDef = if (forced_format) |id|
        hexplore.byId(id) orelse return fail(err_out, "unknown format \"{s}\" (see --list)", .{id})
    else
        hexplore.detect(bytes);

    var sink = core.Sink.init(arena);

    if (chosen) |f| {
        try out.print("{s}: {s} ({d} bytes)\n{s}\n\n", .{ file_path, f.name, bytes.len, f.description });
        f.parse(bytes, &sink) catch |e| {
            try sink.addf(bytes.len, 0, .warning, "parser stopped early: {t}", .{e});
        };
    } else {
        try out.print("{s}: unknown format ({d} bytes) -- plain hex dump\n", .{ file_path, bytes.len });
        try out.writeAll("supported formats: ");
        for (hexplore.formats, 0..) |f, fi| {
            try out.print("{s}{s}", .{ if (fi != 0) ", " else "", f.id });
        }
        try out.writeAll("\n\n");
        try sink.add(0, bytes.len, .data, "raw bytes (no annotator matched the magic bytes)");
    }

    try render.render(out, bytes, sink.regions.items, opts);
    try out.flush();
}

fn fail(err_out: *Io.Writer, comptime fmt: []const u8, args: anytype) !void {
    try err_out.print("hexplore: " ++ fmt ++ "\n", args);
    try err_out.flush();
    std.process.exit(1);
}
