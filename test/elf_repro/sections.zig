//! Three sections that exist only because a `linksection` names them, used from three files, for
//! `run.sh` (fork issue #12). Which of them the linker hears of first depends on thread timing.
const std = @import("std");
const a = @import("sections_a.zig");
const b = @import("sections_b.zig");

var mid: u32 linksection(".repro_mid") = 30;

fn inMid(x: u32) linksection(".repro_mid_text") u32 {
    return x + mid;
}

pub fn main() void {
    var x: u32 = 1;
    _ = &x;
    std.debug.print("sections {d} {d} {d}\n", .{ a.inAlpha(x), inMid(x), b.inZeta(x) });
}
