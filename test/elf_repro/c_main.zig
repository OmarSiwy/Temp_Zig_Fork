//! A Zig program with two C files of one basename, for `run.sh` and `ci/macho-repro.sh` (fork
//! issue #12). The C objects are finished in any order.
const std = @import("std");
extern fn util_a(x: c_int) c_int;
extern fn util_b(x: c_int) c_int;

pub fn main() void {
    var x: c_int = 4;
    _ = &x;
    std.debug.print("util {d} {d}\n", .{ util_a(x), util_b(x) });
}
