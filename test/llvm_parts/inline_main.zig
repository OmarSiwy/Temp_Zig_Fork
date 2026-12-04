//! Gate 4 of issue #9. The helpers are spread over the parts, so some calls cross a part boundary.
fn add(x: u32, y: u32) u32 {
    return x +% y;
}
fn mul(x: u32, y: u32) u32 {
    return x *% y;
}
fn rot(x: u32) u32 {
    return (x << 5) | (x >> 27);
}
fn mix(x: u32, y: u32) u32 {
    return rot(add(mul(x, 31), y));
}

/// Through a pointer, so that it exists under a name of its own.
fn sum(xs: [*]const u32, len: usize) callconv(.c) u32 {
    var t: u32 = 0;
    for (xs[0..len]) |x| t = mix(t, x);
    return t;
}
comptime {
    @export(&sum, .{ .name = "inline_sum" });
}

pub fn main() void {}
