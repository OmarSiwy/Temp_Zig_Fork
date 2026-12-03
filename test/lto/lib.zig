//! A dynamic library for `run.sh` (fork issue #9): its dynamic symbols must be the same in every LTO
//! and split mode.
var state: u32 = 3;

noinline fn internal(x: u32) u32 {
    state +%= x;
    return state;
}

export fn lto_lib_visible(x: u32) u32 {
    return internal(x) + hidden(x);
}

fn hidden(x: u32) callconv(.c) u32 {
    return x *% 5;
}
comptime {
    @export(&hidden, .{ .name = "lto_lib_hidden", .visibility = .hidden });
}

export var lto_lib_var: u32 = 9;
