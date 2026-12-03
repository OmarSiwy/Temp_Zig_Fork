//! Content identities for names the compiler makes up (issue #8, P7).
//!
//! An `InternPool.Index` encodes the thread that created the value, so it cannot appear in a name
//! that must be the same on every run. An identity is a 64-bit hash built only from content: every
//! index inside a key is replaced by the identity of what it points to. Equal content gives an
//! equal identity whatever the analysis order or thread count.
//!
//! Used only while `zcu.sema.order_independent` is set. With one thread and the default order the
//! compiler keeps upstream's counters and never calls into this file.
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
//! `--name-hash-seed` changes every identity, to get out of a 64-bit collision that
//! `NameClashTable` found.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Wyhash = std.hash.Wyhash;

const Zcu = @import("../Zcu.zig");
const InternPool = @import("../InternPool.zig");
const Index = InternPool.Index;
const SemaParallel = Zcu.SemaParallel;

/// Deep enough for any real type; past it the remaining structure is summarized by a constant.
/// ponytail: comptime pointer chains longer than this whose links hold equal content get equal
/// identities, which `NameClashTable` then reports. Hash bottom-up if a real program needs it.
const max_depth = 512;

/// Identities computed so far, used by one thread at a time.
pub const Cache = std.AutoHashMapUnmanaged(Index, u64);

const Ctx = struct {
    zcu: *Zcu,
    /// `null` to compute without a cache (and without allocating), for callers that only have a
    /// `*const Zcu`, such as type-name printers.
    cache: ?*Cache,
    depth: u32,

    fn ip(c: Ctx) *InternPool {
        return &c.zcu.intern_pool;
    }

    fn deeper(c: Ctx) Ctx {
        return .{ .zcu = c.zcu, .cache = c.cache, .depth = c.depth + 1 };
    }

    fn fromThread(pt: Zcu.PerThread) Ctx {
        return .{ .zcu = pt.zcu, .cache = &SemaParallel.thread(pt.zcu, pt.tid).identities, .depth = 0 };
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
    _ = c.cache.?.remove(index);
    return id;
}

/// Like `ofValue`, for linker code, most of which has no `PerThread`. Only one thread at a time
/// runs linker code (the link task, then the main thread once that task has ended), so it has a
/// cache of its own and never touches the cache of an analysis thread.
pub fn ofValueInLinker(zcu: *Zcu, index: Index) Allocator.Error!u64 {
    return valueIdentity(.{ .zcu = zcu, .cache = &zcu.sema.linker_identities, .depth = 0 }, index);
}

/// Like `ofValue`, without a cache. Never allocates. For printers that have no `PerThread`.
pub fn ofValueUncached(zcu: *const Zcu, index: Index) u64 {
    return valueIdentity(.{ .zcu = @constCast(zcu), .cache = null, .depth = 0 }, index) catch unreachable;
}

/// Like `ofNav`, without a cache. Never allocates.
pub fn ofNavUncached(zcu: *const Zcu, nav: InternPool.Nav.Index) u64 {
    return navIdentity(.{ .zcu = @constCast(zcu), .cache = null, .depth = 0 }, nav) catch unreachable;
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
    if (c.depth >= max_depth) return 0x64656570; // "deep"
    if (c.cache) |m| if (m.get(index)) |id| return id;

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
    const id = h.final();
    if (c.cache) |m| try m.put(c.zcu.gpa, index, id);
    return id;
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
