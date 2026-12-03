//! Who holds each made-up name (issue #8, P7).
//!
//! The compiler makes up names from 64-bit content hashes (`Identity.zig`). Two different things
//! with the same hash would get the same name. Every made-up name is therefore claimed here once,
//! when its symbol is created. If something else holds it already, then
//! - in the first update the clash is recorded, and `Compilation` reports it as an error;
//! - in a later incremental update the new thing takes a name ending in `_g<update>`. A type keeps
//!   its name across updates although the ZIR instruction it was hashed from may have moved, so a
//!   new type can compute a name that an old one holds without any hash collision.
//!
//! The LLVM backend does not claim its symbol names here: a part notices by itself when it makes
//! up a name twice, and only records that (`addLlvm`).
//!
//! Empty unless `zcu.sema.order_independent` is set or the ZCU has several LLVM parts.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const InternPool = @import("../InternPool.zig");
const Index = InternPool.Index;
const NameClashTable = @This();

shards: [shard_count]Shard = @splat(.{}),
/// Number of the current update, 0 for the first. A copy of `zcu.generation`, which the main thread
/// increments while the linker can still be naming symbols. Set by `SemaParallel.beginUpdate`.
update: u32 = 0,
/// Taken inside a shard's mutex.
clashes_mutex: Io.Mutex = .init,
/// Read without the mutex once all threads are done.
clashes: std.ArrayList(Clash) = .empty,
/// LLVM symbol names that one part made up for two different things, each name once. Guarded by
/// `clashes_mutex`, and read without it once all threads are done.
llvm: std.ArrayList([]const u8) = .empty,
/// Number of `addLlvm` calls. Guarded by `clashes_mutex`.
llvm_renames: u32 = 0,

/// Threads meet on one shard only if they make up names at the same moment.
const shard_count = 16;

const Shard = struct {
    mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    owners: std.AutoHashMapUnmanaged(Key, Index) = .empty,
};

pub const Key = struct {
    kind: Kind,
    /// Whether the name ends in `_g<update>` because its first choice was taken.
    renamed: bool = false,
    /// For `.frontend`, the interned fully qualified name. Otherwise the identity in the name.
    id: u64,

    pub const Kind = enum {
        /// A type or a generic function instance.
        frontend,
        /// An anonymous constant, named by the linker.
        uav,
        lazy_code,
        lazy_const_data,

        /// What linker names of this kind start with.
        pub fn prefix(kind: Kind) []const u8 {
            return switch (kind) {
                .frontend => unreachable, // the name is interned
                .uav => "__anon_",
                .lazy_code => "__lazy_code_",
                .lazy_const_data => "__lazy_const_data_",
            };
        }
    };
};

/// `owners[0]` had the name first.
pub const Clash = struct { key: Key, owners: [2]Index };

pub const Result = enum {
    /// Use the name. This is also the result for a clash that was recorded as an error.
    keep,
    /// Append `_g<update>` and claim again with `renamed` set, which always gives `keep`.
    rename,
};

/// Any thread. `owner` is the thing to be named. Claiming a name again for its owner is harmless.
pub fn claim(t: *NameClashTable, gpa: Allocator, io: Io, key: Key, owner: Index) Allocator.Error!Result {
    const shard = t.shardOf(key);
    shard.mutex.lockUncancelable(io);
    defer shard.mutex.unlock(io);

    const gop = try shard.owners.getOrPut(gpa, key);
    if (!gop.found_existing) gop.value_ptr.* = owner;
    const holder = gop.value_ptr.*;
    if (holder == owner) return .keep;
    if (t.update > 0 and !key.renamed) return .rename;

    t.clashes_mutex.lockUncancelable(io);
    defer t.clashes_mutex.unlock(io);
    for (t.clashes.items) |clash| {
        if (clash.owners[0] == holder and clash.owners[1] == owner) return .keep;
    }
    try t.clashes.append(gpa, .{ .key = key, .owners = .{ holder, owner } });
    return .keep;
}

/// Gives up the name of a type whose creation was cancelled, since it will be created again under
/// another index. Does nothing if `owner` does not hold `name`.
pub fn release(t: *NameClashTable, io: Io, name: InternPool.NullTerminatedString, owner: Index) void {
    var key: Key = .{ .kind = .frontend, .id = @backingInt(name) };
    const shard = t.shardOf(key);
    shard.mutex.lockUncancelable(io);
    defer shard.mutex.unlock(io);
    for ([_]bool{ false, true }) |renamed| {
        key.renamed = renamed;
        if (shard.owners.get(key) == owner) assert(shard.owners.remove(key));
    }

    t.clashes_mutex.lockUncancelable(io);
    defer t.clashes_mutex.unlock(io);
    var i: usize = 0;
    while (i < t.clashes.items.len) {
        const clash = t.clashes.items[i];
        if (clash.key.kind == .frontend and (clash.owners[0] == owner or clash.owners[1] == owner)) {
            _ = t.clashes.swapRemove(i);
        } else i += 1;
    }
}

/// Any thread. Records that an LLVM part made up `name` for a second thing (`Object.uniqueName` in
/// `codegen/llvm.zig`). `Compilation` reports it as an error, and emits nothing from the parts.
/// Returns a number that no other call returns, for the name the second thing has until then.
pub fn addLlvm(t: *NameClashTable, gpa: Allocator, io: Io, name: []const u8) Allocator.Error!u32 {
    t.clashes_mutex.lockUncancelable(io);
    defer t.clashes_mutex.unlock(io);
    for (t.llvm.items) |known| {
        if (std.mem.eql(u8, known, name)) break;
    } else {
        const copy = try gpa.dupe(u8, name);
        errdefer gpa.free(copy);
        try t.llvm.append(gpa, copy);
    }
    t.llvm_renames += 1;
    return t.llvm_renames;
}

/// Any thread. Whether `addLlvm` has recorded a name.
pub fn anyLlvm(t: *NameClashTable, io: Io) bool {
    t.clashes_mutex.lockUncancelable(io);
    defer t.clashes_mutex.unlock(io);
    return t.llvm.items.len != 0;
}

pub fn deinit(t: *NameClashTable, gpa: Allocator) void {
    for (&t.shards) |*shard| shard.owners.deinit(gpa);
    t.clashes.deinit(gpa);
    for (t.llvm.items) |name| gpa.free(name);
    t.llvm.deinit(gpa);
    t.* = undefined;
}

fn shardOf(t: *NameClashTable, key: Key) *Shard {
    return &t.shards[@intCast(key.id % shard_count)];
}

test NameClashTable {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var t: NameClashTable = .{};
    defer t.deinit(gpa);

    const a: Index = @fromBackingInt(1000);
    const b: Index = @fromBackingInt(1001);
    const uav: Key = .{ .kind = .uav, .id = 7 };

    // First update: the second owner is recorded as a clash, once.
    try std.testing.expectEqual(Result.keep, try t.claim(gpa, io, uav, a));
    try std.testing.expectEqual(Result.keep, try t.claim(gpa, io, uav, a));
    try std.testing.expectEqual(0, t.clashes.items.len);
    try std.testing.expectEqual(Result.keep, try t.claim(gpa, io, .{ .kind = .lazy_code, .id = 7 }, b));
    try std.testing.expectEqual(0, t.clashes.items.len);
    for (0..2) |_| try std.testing.expectEqual(Result.keep, try t.claim(gpa, io, uav, b));
    try std.testing.expectEqual(1, t.clashes.items.len);
    try std.testing.expectEqual([2]Index{ a, b }, t.clashes.items[0].owners);

    // A cancelled type gives its name back, and takes its clash with it.
    const name: InternPool.NullTerminatedString = @fromBackingInt(42);
    const ty: Key = .{ .kind = .frontend, .id = @backingInt(name) };
    _ = try t.claim(gpa, io, ty, a);
    _ = try t.claim(gpa, io, ty, b);
    try std.testing.expectEqual(2, t.clashes.items.len);
    t.release(io, name, a);
    try std.testing.expectEqual(1, t.clashes.items.len);
    try std.testing.expectEqual(Result.keep, try t.claim(gpa, io, ty, b));
    try std.testing.expectEqual(1, t.clashes.items.len);

    // Later updates rename instead.
    t.update = 3;
    try std.testing.expectEqual(Result.rename, try t.claim(gpa, io, ty, a));
    var renamed = ty;
    renamed.renamed = true;
    try std.testing.expectEqual(Result.keep, try t.claim(gpa, io, renamed, a));
    try std.testing.expectEqual(1, t.clashes.items.len);

    // An LLVM name is recorded once, and every call gets a number of its own.
    try std.testing.expect(!t.anyLlvm(io));
    try std.testing.expectEqual(1, try t.addLlvm(gpa, io, "__anon_0"));
    try std.testing.expectEqual(2, try t.addLlvm(gpa, io, "__anon_0"));
    try std.testing.expectEqual(1, t.llvm.items.len);
    try std.testing.expect(t.anyLlvm(io));
}
