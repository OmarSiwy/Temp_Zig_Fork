// Issue #8: symbol names the linker makes up (`__anon_*`, `__lazy_*`) must not depend on analysis
// order. `run.sh` compares the symbols of this file.
const Color = enum(u8) { red, green };
const Shape = enum(u8) { circle, square };
const List = struct { label: []const u8, next: ?*const List };

/// Reified at one place for every list of names. Content hashes must keep the lists apart although
/// the names joined together are equal.
fn Names(comptime names: []const []const u8) type {
    return @Enum(u8, .exhaustive, names, &.{ 0, 1 });
}
comptime {
    if (Names(&.{ "ab", "c" }) == Names(&.{ "a", "bc" })) @compileError("types with different fields are equal");
}

fn show(x: anytype) usize {
    const list: *const List = &.{ .label = @typeName(@TypeOf(x)), .next = &.{ .label = "end", .next = null } };
    return list.label.len;
}
export fn colorName(c: Color) [*]const u8 {
    return @tagName(c).ptr;
}
export fn shapeName(s: Shape) [*]const u8 {
    return @tagName(s).ptr;
}
export fn errorName(i: u16) [*]const u8 {
    return @errorName(@errorFromInt(i)).ptr;
}
export fn table(i: usize) u32 {
    const values: []const u32 = &.{ 3, 1, 4, 1, 5 };
    return values[i];
}
export fn lists(a: u8, b: u16) usize {
    return show(a) + show(b) + show(.{ .x = a });
}
