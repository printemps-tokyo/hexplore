//! hexplore library root: pure parsing + rendering logic, no process I/O.
//!
//! The CLI in main.zig is a thin wrapper around this module, so the
//! annotators can also be reused as a library.

const std = @import("std");

pub const core = @import("core.zig");
pub const render = @import("render.zig");

pub const png = @import("formats/png.zig");
pub const gif = @import("formats/gif.zig");
pub const wav = @import("formats/wav.zig");
pub const zip = @import("formats/zip.zig");
pub const jpeg = @import("formats/jpeg.zig");
pub const pdf = @import("formats/pdf.zig");
pub const elf = @import("formats/elf.zig");
pub const wasm = @import("formats/wasm.zig");

/// Format registry. Adding a format = a new src/formats/*.zig exporting a
/// `def: core.FormatDef` plus one entry here.
pub const formats = [_]core.FormatDef{ png.def, gif.def, wav.def, zip.def, jpeg.def, pdf.def, elf.def, wasm.def };

/// Pick a format by sniffing magic bytes; null means "unknown, fall back
/// to a plain dump".
pub fn detect(bytes: []const u8) ?core.FormatDef {
    for (formats) |f| {
        if (f.detect(bytes)) return f;
    }
    return null;
}

/// Look up a format by its `--format` id.
pub fn byId(id: []const u8) ?core.FormatDef {
    for (formats) |f| {
        if (std.mem.eql(u8, f.id, id)) return f;
    }
    return null;
}

test {
    _ = @import("test.zig");
}
