const state = @import("state.zig");
fn user(comptime i: u32) u32 {
    return i + state.value + @sizeOf(state.B);
}
pub fn main() !void {
    var sum: u32 = 0;
    inline for (0..64) |i| sum += user(i);
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout_writer.interface.print("{d}\n", .{sum});
}
const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();
