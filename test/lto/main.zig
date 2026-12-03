//! A Zig program and a C file (`add.c`) that call each other, for `run.sh` (fork issue #9).
//! Covers what every LTO and split mode must keep: exports, a hidden export used from C, a weak
//! export, an export that nothing refers to, and a thread-local variable.
const std = @import("std");

extern fn lto_c_add(a: c_int, b: c_int) c_int;
extern fn lto_c_all(x: c_int) c_int;

export fn lto_zig_twice(x: c_int) c_int {
    return x * 2;
}

fn hidden(x: c_int) callconv(.c) c_int {
    return x + 100;
}
fn weak() callconv(.c) c_int {
    return 7;
}
comptime {
    @export(&hidden, .{ .name = "lto_zig_hidden", .visibility = .hidden });
    @export(&weak, .{ .name = "lto_zig_weak", .linkage = .weak });
}
extern fn lto_zig_weak() c_int;

export fn lto_zig_unreferenced(x: c_int) c_int {
    return x - 1;
}

threadlocal var tls: c_int = 5;
export fn lto_zig_tls() c_int {
    tls += 1;
    return tls;
}

/// Not `noinline`: with `-flto=thin` and several parts, `lto_c_add` is inlined here.
fn addTwice(a: c_int, b: c_int) c_int {
    return lto_c_add(a, b) + lto_c_add(b, a);
}

pub fn main() void {
    var a: c_int = 1;
    var b: c_int = 2;
    _ = .{ &a, &b };
    std.debug.print("add {d} all {d} weak {d} tls {d}\n", .{ addTwice(a, b), lto_c_all(3), lto_zig_weak(), tls });
}
