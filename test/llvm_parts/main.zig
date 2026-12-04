//! Everything here refers to declarations that `-fllvm-parts` puts into different LLVM modules
//! (issue #9). `run.sh` checks that the program prints the same with every number of parts.
const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;

// Symbols shared between parts: variables, thread-locals, functions, function pointers.
var counter: u32 = 1;
threadlocal var tls_counter: u32 = 10;

noinline fn bump(by: u32) u32 {
    counter += by;
    tls_counter += by;
    return counter;
}
noinline fn readTls() u32 {
    return tls_counter;
}

// An anonymous constant has one address, whichever part mentions it.
const shared_ptr: *const [4]u32 = &.{ 1, 2, 3, 4 };
noinline fn ptrA() *const [4]u32 {
    return shared_ptr;
}
noinline fn ptrB() *const [4]u32 {
    return shared_ptr;
}
// The same contents with a greater alignment, which needs a declaration of its own.
const over_aligned_array: [4]u32 align(64) = .{ 1, 2, 3, 4 };
const over_aligned: *align(64) const [4]u32 = &over_aligned_array;
noinline fn ptrC() *align(64) const [4]u32 {
    return over_aligned;
}

// Two types with the same fully qualified name; so are their methods.
noinline fn sameNames(x: u32) u32 {
    const a = blk: {
        const S = struct {
            var state: u32 = 3;
            noinline fn f(y: u32) u32 {
                return y + state;
            }
        };
        break :blk S.f(x);
    };
    const b = blk: {
        const S = struct {
            var state: u32 = 5;
            noinline fn f(y: u32) u32 {
                return y * state;
            }
        };
        break :blk S.f(x);
    };
    return a * 1000 + b;
}

// Generic instances.
fn Pair(comptime T: type) type {
    return struct {
        a: T,
        b: T,
        noinline fn sum(p: *const @This()) T {
            return p.a + p.b;
        }
    };
}

// Functions the compiler generates for an enum, and the error name table.
const Color = enum(u8) { red = 1, green = 7, blue = 200 };
noinline fn colorName(c: Color) []const u8 {
    return @tagName(c);
}
noinline fn colorNameAgain(c: Color) []const u8 {
    return @tagName(c);
}
const Failure = error{ TooSmall, TooBig };
noinline fn check(x: u32) Failure!u32 {
    if (x < 5) return error.TooSmall;
    if (x > 50) return error.TooBig;
    return x;
}
noinline fn errorText(e: anyerror) []const u8 {
    return @errorName(e);
}
noinline fn errorTextAgain(e: anyerror) []const u8 {
    return @errorName(e);
}

// Exports, and extern declarations that they resolve.
export fn llvm_parts_add(a: c_int, b: c_int) c_int {
    return a + b;
}
export var llvm_parts_var: c_int = 40;
const ext = struct {
    extern fn llvm_parts_add(a: c_int, b: c_int) c_int;
    extern var llvm_parts_var: c_int;
};
noinline fn viaExtern() c_int {
    ext.llvm_parts_var += 1;
    return ext.llvm_parts_add(ext.llvm_parts_var, 1);
}
fn weakTarget() callconv(.c) c_int {
    return 1;
}
fn strongTarget() callconv(.c) c_int {
    return 2;
}
comptime {
    @export(&weakTarget, .{ .name = "llvm_parts_pick", .linkage = .weak });
    @export(&strongTarget, .{ .name = "llvm_parts_pick", .linkage = .strong });
}
extern fn llvm_parts_pick() c_int;

// A jump table and a table of function pointers.
noinline fn step(op: u8, x: u32) u32 {
    return sw: switch (op) {
        0 => x + 1,
        1 => x * 3,
        2 => x ^ 0xff,
        3 => x -% 7,
        4 => continue :sw 1,
        5 => x << 2,
        else => x,
    };
}
const ops: [3]*const fn (u32) u32 = .{ bump, sameNames, double };
noinline fn double(x: u32) u32 {
    return x * 2;
}

pub fn main() void {
    print("bump {d} {d} tls {d}\n", .{ bump(1), bump(2), readTls() });
    assert(ptrA() == ptrB());
    assert(std.mem.isAligned(@intFromPtr(ptrC()), 64));
    print("const {any} {any}\n", .{ ptrA().*, ptrC().* });
    print("names {d}\n", .{sameNames(4)});
    print("pair {d} {d}\n", .{ (Pair(u32){ .a = 1, .b = 2 }).sum(), (Pair(i64){ .a = -1, .b = -2 }).sum() });
    print("enum {s} {s}\n", .{ colorName(.green), colorNameAgain(.blue) });
    for ([_]u32{ 1, 10, 100 }) |x| {
        if (check(x)) |ok| print("ok {d}\n", .{ok}) else |e| print("error {s} {s}\n", .{ errorText(e), errorTextAgain(e) });
    }
    print("extern {d} pick {d}\n", .{ viaExtern(), llvm_parts_pick() });
    var x: u32 = 9;
    for (0..12) |i| x = step(@intCast(i % 7), x);
    for (ops) |op| x +%= op(3);
    print("ops {d}\n", .{x});
}
