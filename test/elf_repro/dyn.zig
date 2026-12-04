//! A program whose tables of dynamic linking change while it is linked, for `run.sh` (fork
//! issue #12, E6). Whether the linker first hears of a use or of a definition depends on timing.
const std = @import("std");
const other = @import("dyn_other.zig");

/// Defined in `dyn_other.zig`. The library has one too, and so does libc: a use that the linker
/// hears of first gets a dynamic symbol, a PLT entry and perhaps a version, and the definition
/// takes them away again.
extern fn atoi(text: [*:0]const u8) c_int;
/// Only the library has these: a PLT entry, and a copy relocation or a GOT entry.
extern fn lib_add(a: c_int, b: c_int) c_int;
extern var lib_counter: c_int;

threadlocal var seen: u32 = 5;

pub fn main() void {
    seen += 1;
    lib_counter += 1;
    std.debug.print("dyn {d} {d} {d} {d} {d}\n", .{
        atoi("7"), lib_add(2, 3), lib_counter, seen, other.table[1](3),
    });
}
