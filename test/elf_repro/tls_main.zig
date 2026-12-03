const std = @import("std");
extern fn get_a() c_int;
extern fn get_b() c_int;
pub fn main() void {
    std.debug.print("a: {d}, b: {d}\n", .{ get_a(), get_b() });
}
