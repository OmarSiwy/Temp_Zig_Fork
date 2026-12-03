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
//! - Function: its owner declaration; a generic instance uses its generic owner, its comptime
//!   arguments and its function type.
//! - Error set: its names, combined in an order-free way.
//! - Everything else: a tag, then each field, recursively.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Wyhash = std.hash.Wyhash;

const Zcu = @import("../Zcu.zig");
const InternPool = @import("../InternPool.zig");
const Index = InternPool.Index;
const SemaParallel = Zcu.SemaParallel;

/// Protects the stack. Past it the remaining structure is summarized by a constant. Such an identity
/// also depends on which parts of the value were in the cache, so no real value may get here: LLVM
/// parts use identities as symbol names (issue #9), and the parts must agree on them. A comptime linked
/// list uses a few levels per node, hence the size.
const max_depth = 2048;

const Ctx = struct {
    zcu: *Zcu,
    /// The thread whose cache is used, or `null` to compute without a cache (and without
    /// allocating), for callers that only have a `*const Zcu`, such as type-name printers.
    tid: ?Zcu.PerThread.Id,
    depth: u32,

    fn ip(c: Ctx) *InternPool {
        return &c.zcu.intern_pool;
    }

    fn deeper(c: Ctx) Ctx {
        return .{ .zcu = c.zcu, .tid = c.tid, .depth = c.depth + 1 };
    }
};

/// Identity of any interned value or type.
pub fn ofValue(pt: Zcu.PerThread, index: Index) Allocator.Error!u64 {
    return valueIdentity(.{ .zcu = pt.zcu, .tid = pt.tid, .depth = 0 }, index);
}

/// Like `ofValue`, without a cache. Never allocates. For printers that have no `PerThread`.
pub fn ofValueUncached(zcu: *const Zcu, index: Index) u64 {
    return valueIdentity(.{ .zcu = @constCast(zcu), .tid = null, .depth = 0 }, index) catch unreachable;
}

/// Like `ofNav`, without a cache. Never allocates.
pub fn ofNavUncached(zcu: *const Zcu, nav: InternPool.Nav.Index) u64 {
    return navIdentity(.{ .zcu = @constCast(zcu), .tid = null, .depth = 0 }, nav) catch unreachable;
}

/// Identity of a declaration.
pub fn ofNav(pt: Zcu.PerThread, nav: InternPool.Nav.Index) Allocator.Error!u64 {
    return navIdentity(.{ .zcu = pt.zcu, .tid = pt.tid, .depth = 0 }, nav);
}

/// Hashes `value` into `h` the way identities are built: indices become identities, strings
/// become bytes. Sema uses it for `type_hash` of reified types.
pub fn hashInto(pt: Zcu.PerThread, h: *Wyhash, value: anytype) Allocator.Error!void {
    return hashAny(.{ .zcu = pt.zcu, .tid = pt.tid, .depth = 0 }, h, value);
}

fn valueIdentity(c: Ctx, index: Index) Allocator.Error!u64 {
    if (index == .none) return 0x6e6f6e65; // "none"
    if (c.depth >= max_depth) return 0x64656570; // "deep"
    const cache = if (c.tid) |tid| &SemaParallel.thread(c.zcu, tid).identities else null;
    if (cache) |m| if (m.get(index)) |id| return id;

    const ip = c.ip();
    const inner = c.deeper();
    var h: Wyhash = .init(0);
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
    if (cache) |m| try m.put(c.zcu.gpa, index, id);
    return id;
}

/// A function is named by where it is declared; a generic instance also by its arguments.
/// `with_type` is false when hashing an inferred error set, to break the cycle through the type.
fn hashFunc(c: Ctx, h: *Wyhash, func: InternPool.Key.Func, index: Index, with_type: bool) Allocator.Error!void {
    const ip = c.ip();
    if (func.generic_owner == .none or func.generic_owner == index) {
        hashU64(h, try navIdentity(c, func.owner_nav));
        return;
    }
    hashU64(h, try valueIdentity(c, func.generic_owner));
    for (func.comptime_args.get(ip)) |arg| hashU64(h, try valueIdentity(c, arg));
    if (with_type) hashU64(h, try valueIdentity(c, func.ty));
}

fn navIdentity(c: Ctx, nav_index: InternPool.Nav.Index) Allocator.Error!u64 {
    const ip = c.ip();
    const nav = ip.getNav(nav_index);
    var h: Wyhash = .init(0x6e6176); // "nav"
    if (nav.analysis) |a| {
        const owner_type = c.zcu.namespacePtr(a.namespace).owner_type;
        hashU64(&h, try valueIdentity(c.deeper(), owner_type));
        h.update(nav.name.toSlice(ip));
    } else {
        h.update(nav.fqn.toSlice(ip));
    }
    return h.final();
}

fn trackedInstIdentity(c: Ctx, tracked: InternPool.TrackedInst.Index) u64 {
    const zcu = c.zcu;
    var h: Wyhash = .init(0x7a6972); // "zir"
    const full = tracked.resolveFull(c.ip()) orelse return h.final();
    const path = zcu.fileByIndex(full.file).path;
    hashU64(&h, @backingInt(path.root));
    h.update(path.sub_path);
    hashU64(&h, @backingInt(full.inst));
    return h.final();
}

fn hashU64(h: *Wyhash, v: u64) void {
    h.update(std.mem.asBytes(&v));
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
        InternPool.NullTerminatedString => return h.update(value.toSlice(ip)),
        InternPool.OptionalNullTerminatedString => return if (value.toSlice(ip)) |s| h.update(s) else hashU64(h, 0),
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
