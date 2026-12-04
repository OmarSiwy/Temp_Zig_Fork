// Issue #8: names of anonymous types and generic instances must not depend on analysis order.
fn id(comptime T: type, x: T) T {
    return x;
}
fn show(x: anytype) void {
    _ = x;
}
fn Wrap(comptime T: type) type {
    return struct { t: T };
}
export fn f(a: u8, b: u16) u32 {
    @compileLog(@typeName(struct { a: u8 }));
    @compileLog(@typeName(Wrap(u8)));
    @compileLog(@typeName(@TypeOf(.{ .x = a })));
    show(@as(u8, 1));
    show(@as(u16, 1));
    return @as(u32, id(u8, a)) + id(u16, b);
}
export fn g() void {
    @compileLog(@typeName(struct { b: u16 }));
}
