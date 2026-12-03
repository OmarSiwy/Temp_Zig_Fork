// Issue #8: the identity of a value must cover all of it, however deep it is, and must not depend on
// which parts of it were hashed before. `run.sh` also compares the symbols of this file.
const Node = struct { next: ?*const Node, value: u32 };

/// All nodes have the same value except the last one, so only the far end tells two lists apart.
fn makeList(len: usize, last: u32) *const Node {
    @setEvalBranchQuota(10_000);
    var head: *const Node = &.{ .next = null, .value = last };
    for (1..len) |_| {
        const node: Node = .{ .next = head, .value = 0 };
        head = &node;
    }
    return head;
}

fn skip(list: *const Node, count: usize) *const Node {
    @setEvalBranchQuota(10_000);
    var node = list;
    for (0..count) |_| node = node.next.?;
    return node;
}

const a = makeList(2000, 1);
const b = makeList(2000, 2);

/// A reified type whose `type_hash` covers the list.
fn Holder(comptime list: *const Node) type {
    return @Struct(.auto, null, &.{"list"}, &.{*const Node}, &.{.{ .default_value_ptr = @ptrCast(&list) }});
}
comptime {
    if (Holder(a) == Holder(b)) @compileError("types with different default values are equal");
    if (@TypeOf(.{ .list = a }) == @TypeOf(.{ .list = b })) @compileError("types with different fields are equal");
}

/// The symbol name is made from the identity of the list.
noinline fn byValue(comptime list: *const Node) u32 {
    return list.value;
}
/// The symbol name is made from the identity of the type, and so from its `type_hash`.
noinline fn byType(comptime T: type) usize {
    return @sizeOf(T);
}
fn use(comptime list: *const Node) usize {
    return byValue(list) + byType(Holder(list)) + byType(@TypeOf(.{ .list = list }));
}

// Each of these starts at another depth of the same list, so the analysis order decides which parts
// are hashed first.
export fn useWhole() usize {
    return use(a);
}
export fn useWholeAgain() usize {
    return use(a);
}
export fn useOther() usize {
    return use(b);
}
export fn useFrom100() usize {
    return use(comptime skip(a, 100));
}
export fn useFrom1000() usize {
    return use(comptime skip(a, 1000));
}
/// Every node becomes an anonymous constant, named by the linker.
export fn nodes() *const anyopaque {
    return a;
}
