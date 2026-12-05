//! Built to hit the two ways LLVM output with several parts used to depend on thread timing
//! (doc/llvm-determinism.md): 32 different struct types of one shape, each with a constant of equal
//! bytes, spread over the parts; and 32 enumerations and variables whose debug descriptions have one
//! name, file and line. test/llvm_parts/run.sh builds it several times and compares the bytes.
const std = @import("std");

fn Box(comptime tag: u32) type {
    return struct {
        p: [*]const u8,
        n: usize,
        const empty: @This() = .{ .p = "x", .n = 1 };
        var hits: u32 = tag;
        noinline fn get(b: *const @This()) usize {
            hits += 1;
            return b.n +% tag +% hits;
        }
    };
}

noinline fn tie(comptime tag: u8) u8 {
    const E = enum(u8) { a = tag, b = tag + 1 };
    const S = struct {
        var state: E = .a;
    };
    S.state = if (S.state == .a) .b else .a;
    return @intFromEnum(S.state);
}

pub fn main() void {
    var sum: usize = 0;
    inline for (0..32) |i| sum +%= Box(i).get(&Box(i).empty) + tie(@intCast(i * 2));
    std.debug.print("{d}\n", .{sum});
}
