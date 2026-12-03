//! Content identities for names the compiler makes up (issue #8, P7).
//!
//! An `InternPool.Index` encodes the thread that created the value, so it cannot appear in a name
//! that must be the same on every run. An identity is a 64-bit hash built only from content: every
//! index inside a key is replaced by the identity of what it points to. Equal content gives an
//! equal identity whatever the analysis order or thread count.
//!
//! Used only while `zcu.sema.order_independent` is set, and for the symbols that LLVM parts share
//! (`Zcu.LlvmParts`). With one thread, the default order and one LLVM part the compiler keeps
//! upstream's counters and never calls into this file.
//!
//! Rules (one row per kind of thing):
//! - Declared container type: file path, ZIR instruction, identity of each capture.
//! - Reified type: ZIR instruction plus `type_hash`, which Sema computes from identities.
//! - Declaration: identity of its namespace's owner type, then its name. Declarations without
//!   analysis info (generic instance owners) use their fully qualified name, which P7 makes stable.
//!   An `@extern` has no declaration of its own and uses its options and ZIR instruction.
//! - Function: its owner declaration and its type; a generic instance uses its generic owner, its
//!   comptime arguments and its function type.
//! - Inferred error set: its function, with the error set left out of the function's type.
//! - Error set: its names, combined in an order-free way.
//! - Everything else: a tag, then each field, recursively. Strings are hashed with their length,
//!   so that the names `ab`, `c` and the names `a`, `bc` differ.
//!
//! An identity covers the whole value, at any depth, and does not depend on what is in the cache.
//! The walk ends: everything a key refers to was interned before it, except an inferred error set
//! and its function, which refer to each other and have a rule of their own above.
//!
//! `--name-hash-seed` changes every identity, to get out of a 64-bit collision that
//! `NameClashTable` found.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Wyhash = std.hash.Wyhash;

const Zcu = @import("../Zcu.zig");
const InternPool = @import("../InternPool.zig");
const Index = InternPool.Index;
const SemaParallel = Zcu.SemaParallel;

/// Bounds the native stack only: from this depth on, `deepIdentity` uses a list instead of recursion.
/// Identities do not depend on it. Few values other than comptime linked lists are this deep.
const max_depth = 64;

/// Identities computed so far, used by one thread at a time.
pub const Cache = std.AutoHashMapUnmanaged(Index, u64);

const Ctx = struct {
    zcu: *Zcu,
    /// Allocates `cache` and `missing`.
    gpa: Allocator,
    /// Holds only complete identities.
    cache: *Cache,
    depth: u32 = 0,
    /// Set inside `deepIdentity`. A value that is not in the cache is then added here instead of
    /// being hashed, and the hash of whatever refers to it is thrown away.
    missing: ?*std.ArrayList(Index) = null,

    fn ip(c: Ctx) *InternPool {
        return &c.zcu.intern_pool;
    }

    fn deeper(c: Ctx) Ctx {
        var inner = c;
        inner.depth += 1;
        return inner;
    }

    fn fromThread(pt: Zcu.PerThread) Ctx {
        return .{ .zcu = pt.zcu, .gpa = pt.zcu.gpa, .cache = &SemaParallel.thread(pt.zcu, pt.tid).identities };
    }

    fn fromLinker(zcu: *Zcu) Ctx {
        return .{ .zcu = zcu, .gpa = zcu.gpa, .cache = &zcu.sema.linker_identities };
    }
};

/// Identity of any interned value or type.
pub fn ofValue(pt: Zcu.PerThread, index: Index) Allocator.Error!u64 {
    return valueIdentity(.fromThread(pt), index);
}

/// Identity of a container type that is still being built. Leaves no cache entry for it: if the
/// type is cancelled, the intern pool can give its index to something else.
pub fn ofUnfinishedType(pt: Zcu.PerThread, index: Index) Allocator.Error!u64 {
    const c: Ctx = .fromThread(pt);
    const id = try valueIdentity(c, index);
    _ = c.cache.remove(index);
    return id;
}

/// Like `ofValue`, for linker code, most of which has no `PerThread`. Only one thread at a time
/// runs linker code (the link task, then the main thread once that task has ended), so it has a
/// cache of its own and never touches the cache of an analysis thread.
pub fn ofValueInLinker(zcu: *Zcu, index: Index) Allocator.Error!u64 {
    return valueIdentity(.fromLinker(zcu), index);
}

/// Like `ofNav`, for linker code. See `ofValueInLinker`.
pub fn ofNavInLinker(zcu: *Zcu, nav: InternPool.Nav.Index) Allocator.Error!u64 {
    return navIdentity(.fromLinker(zcu), nav);
}

/// Like `ofValue`, for printers, which run on any thread and have no `PerThread`. Keeps nothing
/// between calls. Allocates only if the value has many parts.
pub fn ofValueUncached(zcu: *const Zcu, index: Index) Allocator.Error!u64 {
    return uncached(zcu, valueIdentity, index);
}

/// Like `ofNav`, for printers. See `ofValueUncached`.
pub fn ofNavUncached(zcu: *const Zcu, nav: InternPool.Nav.Index) Allocator.Error!u64 {
    return uncached(zcu, navIdentity, nav);
}

/// Calls `identity` with a cache that lives for this call. Without one, a value that refers to the
/// same part many times would take exponential time.
fn uncached(zcu: *const Zcu, comptime identity: anytype, index: anytype) Allocator.Error!u64 {
    var buffer: [2048]u8 = undefined;
    var bfa: std.heap.BufferFirstAllocator = .init(&buffer, zcu.gpa);
    const gpa = bfa.allocator();
    var cache: Cache = .empty;
    defer cache.deinit(gpa);
    return identity(.{ .zcu = @constCast(zcu), .gpa = gpa, .cache = &cache }, index);
}

/// Identity of a declaration.
pub fn ofNav(pt: Zcu.PerThread, nav: InternPool.Nav.Index) Allocator.Error!u64 {
    return navIdentity(.fromThread(pt), nav);
}

/// Hashes `value` into `h` the way identities are built: indices become identities, strings
/// become bytes. Sema uses it for `type_hash` of reified types.
pub fn hashInto(pt: Zcu.PerThread, h: *Wyhash, value: anytype) Allocator.Error!void {
    return hashAny(.fromThread(pt), h, value);
}

/// A hasher for one kind of identity. `kind` keeps different kinds apart.
pub fn hasher(zcu: *const Zcu, kind: u64) Wyhash {
    return .init(kind ^ zcu.sema.config.name_hash_seed);
}

fn valueIdentity(c: Ctx, index: Index) Allocator.Error!u64 {
    if (index == .none) return 0x6e6f6e65; // "none"
    if (c.cache.get(index)) |id| return id;
    if (c.missing) |missing| {
        try missing.append(c.gpa, index);
        return 0; // not used, see `Ctx.missing`
    }
    if (c.depth >= max_depth) return deepIdentity(c, index);
    const id = try hashValue(c, index);
    try c.cache.put(c.gpa, index, id);
    return id;
}

/// Same result as `hashValue`, without recursion. Hashes a value up to twice: once to find the parts
/// whose identities are missing, and again when they are known.
fn deepIdentity(c: Ctx, index: Index) Allocator.Error!u64 {
    @branchHint(.cold);
    assert(c.missing == null);
    var todo: std.ArrayList(Index) = .empty;
    defer todo.deinit(c.gpa);
    var inner = c;
    inner.missing = &todo;

    try todo.append(c.gpa, index);
    while (todo.items.len > 0) { // ends because values have no cycles, see the top of this file
        const len = todo.items.len;
        const top = todo.items[len - 1];
        // The same value can be in the list more than once.
        if (!c.cache.contains(top)) {
            const id = try hashValue(inner, top);
            if (todo.items.len > len) continue; // its parts first, then `top` again
            try c.cache.put(c.gpa, top, id);
        }
        assert(todo.items.len == len);
        todo.items.len = len - 1;
    }
    return c.cache.get(index).?;
}

/// Hashes the key of `index`. Parts of it go through `valueIdentity`.
fn hashValue(c: Ctx, index: Index) Allocator.Error!u64 {
    const ip = c.ip();
    const inner = c.deeper();
    var h = hasher(c.zcu, 0);
    const key = ip.indexToKey(index);
    hashU64(&h, @backingInt(std.meta.activeTag(key)));
    switch (key) {
        .func => |func| try hashFunc(inner, &h, func, index, true),
        .inferred_error_set_type => |func| {
            // Not through `valueIdentity(func)`: the function's type refers back to this set.
            try hashFunc(inner, &h, ip.indexToKey(func).func, func, false);
        },
        .error_set_type => |es| {
            // Names are sorted by string index, which depends on interning order.
            var sum: u64 = 0;
            for (es.names.get(ip)) |name| sum +%= Wyhash.hash(1, name.toSlice(ip));
            hashU64(&h, es.names.len);
            hashU64(&h, sum);
        },
        .aggregate => |agg| {
            hashU64(&h, try valueIdentity(inner, agg.ty));
            switch (agg.storage) {
                .bytes => |bytes| {
                    hashU64(&h, 0);
                    h.update(bytes.toSlice(ip.aggregateTypeLenIncludingSentinel(agg.ty), ip));
                },
                .elems => |elems| {
                    hashU64(&h, 1);
                    for (elems) |e| hashU64(&h, try valueIdentity(inner, e));
                },
                .repeated_elem => |e| {
                    hashU64(&h, 2);
                    hashU64(&h, try valueIdentity(inner, e));
                },
            }
        },
        .memoized_call => unreachable, // never a value
        inline else => |payload| try hashAny(inner, &h, payload),
    }
    return h.final();
}

/// A function is named by where it is declared; a generic instance also by its arguments.
/// `with_type` is false when hashing an inferred error set: the set is then left out of the
/// function's type, as in the intern pool's own key, to break the cycle through the type.
fn hashFunc(c: Ctx, h: *Wyhash, func: InternPool.Key.Func, index: Index, with_type: bool) Allocator.Error!void {
    const ip = c.ip();
    const is_instance = func.generic_owner != .none and func.generic_owner != index;
    if (is_instance) {
        hashU64(h, try valueIdentity(c, func.generic_owner));
        for (func.comptime_args.get(ip)) |arg| hashU64(h, try valueIdentity(c, arg));
    } else {
        hashU64(h, try navIdentity(c, func.owner_nav));
    }
    if (with_type) {
        // Also for a plain function: one coerced to another type is a different value.
        hashU64(h, try valueIdentity(c, func.ty));
    } else if (is_instance) {
        // Instances can differ in nothing but the types of their runtime parameters.
        var ty = ip.indexToFuncType(func.ty).?;
        ty.return_type = ip.errorUnionPayload(ty.return_type);
        try hashAny(c, h, ty);
    }
}

fn navIdentity(c: Ctx, nav_index: InternPool.Nav.Index) Allocator.Error!u64 {
    const ip = c.ip();
    const nav = ip.getNav(nav_index);
    var h = hasher(c.zcu, 0x6e6176); // "nav"
    if (nav.analysis) |a| {
        const owner_type = c.zcu.namespacePtr(a.namespace).owner_type;
        hashU64(&h, try valueIdentity(c.deeper(), owner_type));
        hashBytes(&h, nav.name.toSlice(ip));
    } else if (nav.getExtern(ip)) |@"extern"| {
        // Two `@extern`s can have the same name. `owner_nav` is this declaration.
        inline for (@typeInfo(InternPool.Key.Extern).@"struct".field_names) |field_name| {
            if (comptime std.mem.eql(u8, field_name, "owner_nav")) continue;
            try hashAny(c.deeper(), &h, @field(@"extern", field_name));
        }
    } else {
        hashBytes(&h, nav.fqn.toSlice(ip));
    }
    return h.final();
}

fn trackedInstIdentity(c: Ctx, tracked: InternPool.TrackedInst.Index) u64 {
    const zcu = c.zcu;
    var h = hasher(c.zcu, 0x7a6972); // "zir"
    const full = tracked.resolveFull(c.ip()) orelse return h.final();
    const path = zcu.fileByIndex(full.file).path;
    hashU64(&h, @backingInt(path.root));
    hashBytes(&h, path.sub_path);
    hashU64(&h, @backingInt(full.inst));
    return h.final();
}

fn hashU64(h: *Wyhash, v: u64) void {
    h.update(std.mem.asBytes(&v));
}

fn hashBytes(h: *Wyhash, bytes: []const u8) void {
    hashU64(h, bytes.len);
    h.update(bytes);
}

/// Hashes any key payload. Index-like types are mapped to identities. Any other non-exhaustive
/// enum is a compile error, so that a new index type cannot leak a thread id into a name.
fn hashAny(c: Ctx, h: *Wyhash, value: anytype) Allocator.Error!void {
    const T = @TypeOf(value);
    const ip = c.ip();
    switch (T) {
        Index => return hashU64(h, try valueIdentity(c, value)),
        InternPool.Nav.Index => return hashU64(h, try navIdentity(c, value)),
        InternPool.Nav.Index.Optional => return if (value.unwrap()) |n| hashU64(h, try navIdentity(c, n)) else hashU64(h, 0),
        InternPool.TrackedInst.Index => return hashU64(h, trackedInstIdentity(c, value)),
        InternPool.NullTerminatedString => return hashBytes(h, value.toSlice(ip)),
        InternPool.OptionalNullTerminatedString => return if (value.toSlice(ip)) |s| hashBytes(h, s) else hashU64(h, std.math.maxInt(u64)),
        InternPool.NamespaceIndex => return hashU64(h, try valueIdentity(c, c.zcu.namespacePtr(value).owner_type)),
        InternPool.CaptureValue => return switch (value.unwrap()) {
            .@"comptime" => |i| hashU64(h, try valueIdentity(c, i)),
            .runtime => |i| hashU64(h, ~try valueIdentity(c, i)),
            .nav_val => |n| hashU64(h, try navIdentity(c, n)),
            .nav_ref => |n| hashU64(h, ~try navIdentity(c, n)),
        },
        // Raw indices into per-thread tables; they carry no content of their own.
        InternPool.OptionalMapIndex, InternPool.MapIndex, Zcu.PerThread.Id => return,
        // Per-Sema allocation numbers: deterministic within one unit's analysis.
        InternPool.ComptimeAllocIndex => return hashU64(h, @backingInt(value)),
        InternPool.Alignment => return hashU64(h, @backingInt(value)),
        InternPool.Key.PtrType.VectorIndex => return hashU64(h, @backingInt(value)),
        else => {},
    }
    switch (@typeInfo(T)) {
        .void => {},
        .bool => hashU64(h, @intFromBool(value)),
        .int => hashU64(h, @as(u64, @truncate(@as(u128, @bitCast(@as(i128, value)))))),
        .float => |f| h.update(std.mem.asBytes(&value)[0..@divExact(f.bits + 7 - (f.bits + 7) % 8, 8)]),
        .@"enum" => |e| {
            if (e.mode == .nonexhaustive) @compileError("Identity: unhandled index-like enum " ++ @typeName(T));
            hashU64(h, @backingInt(value));
        },
        .optional => if (value) |v| {
            hashU64(h, 1);
            try hashAny(c, h, v);
        } else hashU64(h, 0),
        .pointer => |p| switch (p.size) {
            .slice => {
                hashU64(h, value.len);
                for (value) |e| try hashAny(c, h, e);
            },
            else => @compileError("Identity: cannot hash pointer type " ++ @typeName(T)),
        },
        .array => for (value) |e| try hashAny(c, h, e),
        .@"struct" => |info| {
            if (comptime isPoolSlice(T)) {
                const items = value.get(ip);
                hashU64(h, items.len);
                for (items) |e| try hashAny(c, h, e);
                return;
            }
            inline for (info.field_names) |name| try hashAny(c, h, @field(value, name));
        },
        .@"union" => |info| {
            const tag_type = info.tag_type orelse @compileError("Identity: untagged union " ++ @typeName(T));
            const tag = std.meta.activeTag(value);
            hashU64(h, @backingInt(tag));
            inline for (info.field_names) |name| {
                if (@field(tag_type, name) == tag) return hashAny(c, h, @field(value, name));
            }
            unreachable;
        },
        else => @compileError("Identity: cannot hash type " ++ @typeName(T)),
    }
}

/// The intern pool's `Slice` types: `start`/`len` into a thread's extra array, read with `get`.
fn isPoolSlice(comptime T: type) bool {
    return @hasDecl(T, "get") and @hasField(T, "start") and @hasField(T, "len");
}
