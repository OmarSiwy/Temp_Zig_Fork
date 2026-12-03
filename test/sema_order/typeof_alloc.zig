//! A comptime call whose body has runtime-mode `@TypeOf` blocks with `const` locals, between
//! comptime-known aggregate stores in the caller. AIR indices used inside the call are reused
//! afterwards, so nothing may still be tracked under them (issue #12).

const S = struct { a: u32, b: [2]u8, c: struct { x: u16, y: u16 } };

fn Pick(comptime n: u32) type {
    const T = @TypeOf(blk: {
        const s: S = .{ .a = n, .b = .{ 1, 2 }, .c = .{ .x = 3, .y = 4 } };
        const p = &s.c;
        const q = s;
        break :blk .{ p.x, q.b[0] };
    });
    return struct { v: T, w: [n]u8 };
}

fn use(x: anytype) void {
    @compileLog(@TypeOf(x));
}

export fn entry(r: u32) u32 {
    const before: S = .{ .a = 5, .b = .{ 6, 7 }, .c = .{ .x = 8, .y = 9 } };
    const A = Pick(3);
    const mid: S = .{ .a = r, .b = .{ 1, 2 }, .c = .{ .x = 3, .y = 4 } };
    const B = Pick(4);
    const after: S = .{ .a = 10, .b = .{ 11, 12 }, .c = .{ .x = 13, .y = 14 } };
    const pa = &after.c;
    const pm = &mid.b;
    comptime {
        if (before.c.y != 9 or after.c.x != 13 or after.b[1] != 12) @compileError("lost a store");
    }
    use(@as(A, undefined));
    use(@as(B, undefined));
    return before.a + mid.a + pa.x + pm[1];
}
