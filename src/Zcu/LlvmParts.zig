//! The LLVM modules of a ZCU and the rules that spread it over them (issue #9, P8).
//!
//! With `-fllvm-parts=N`, N `Object`s ("parts") are built, each behind its own mutex, so N threads
//! can lower functions at once. With one part everything here is a plain call into that part.
//!
//! What goes where, with more than one part:
//! - A declaration: the part its content identity selects (`partOf`). Other parts refer to it by
//!   name. They get a placeholder while lowering, which `Object.flush` turns into an LLVM
//!   declaration once every type, alignment and linkage in the program is known.
//! - An extern declaration: every part that mentions it, also at flush.
//! - An anonymous constant, `__zig_tag_name_*`, `__zig_is_named_enum_value_*`: the part selected by
//!   the identity of the value or type. A part that needs one declares it, and asks the owner to
//!   define it through `Part.pending`.
//! - An export: the part of its target, because an alias must be in the module of its aliasee.
//! - The error name table and module-level assembly: part 0.
//! - Debug information of a type: every part that uses the type.
//!
//! Locking. `Part.mutex` guards the part's object. A thread holds at most one of them, and never
//! waits for analysis while it does, so two threads cannot wait for each other's parts. Requests to
//! another part go through its `pending` list, whose mutex is a leaf. Whoever takes a part next, or
//! `finish`, handles them.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Builder = std.zig.llvm.Builder;

const Air = @import("../Air.zig");
const InternPool = @import("../InternPool.zig");
const LlvmObject = @import("../codegen/llvm.zig").Object;
const Zcu = @import("../Zcu.zig");
const Identity = Zcu.Identity;
const dev = @import("../dev.zig");
const link = @import("../link.zig");

pub const Part = struct {
    /// Guards `object` and `batch`.
    mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    /// `null` once the module was serialized and is no longer needed.
    object: ?LlvmObject.Ptr = null,
    /// Requests being handled by the holder of `mutex`. Swapped with `pending`, to keep both lists'
    /// memory.
    batch: std.ArrayList(Request) = .empty,
    /// Guards `pending`. A leaf lock.
    pending_mutex: Io.Mutex = .init,
    pending: std.ArrayList(Request) = .empty,

    comptime {
        assert(@alignOf(Part) >= std.atomic.cache_line);
    }
};

/// Work for a part that another thread found while it did not hold that part.
pub const Request = union(enum) {
    /// Define this anonymous constant, with at least this alignment.
    uav: struct {
        val: InternPool.Index,
        @"addrspace": std.lang.AddressSpace,
        @"align": Builder.Alignment,
    },
    /// Define `__zig_tag_name_*` for this enum.
    enum_tag_name: InternPool.Index,
    /// Define `__zig_is_named_enum_value_*` for this enum.
    is_named_enum_value: InternPool.Index,
    container_type: struct { ty: InternPool.Index, success: bool },
};

/// `arena` must live as long as the parts do.
pub fn init(arena: Allocator, zcu: *Zcu, count: u32) Allocator.Error!void {
    dev.check(.llvm_backend);
    assert(zcu.llvm_parts.len == 0);
    assert(count > 0);
    const parts = try arena.alloc(Part, count);
    for (parts) |*part| part.* = .{};
    // `Object` reads the number of parts, so set this first.
    zcu.llvm_parts = parts;
    for (parts, 0..) |*part, index| part.object = try LlvmObject.create(arena, zcu, @intCast(index));
}

pub fn deinit(zcu: *Zcu) void {
    for (zcu.llvm_parts) |*part| {
        if (part.object) |object| object.deinit();
        part.batch.deinit(zcu.gpa);
        part.pending.deinit(zcu.gpa);
    }
    zcu.llvm_parts = &.{};
}

/// The index of the part that defines the thing with this content identity. Identities contain no
/// `InternPool` index, so the answer is the same on every run and for every thread count.
pub fn partOf(zcu: *const Zcu, identity: u64) u32 {
    return @intCast(identity % zcu.llvm_parts.len);
}

fn partOfNav(pt: Zcu.PerThread, nav: InternPool.Nav.Index) Allocator.Error!*Part {
    const parts = pt.zcu.llvm_parts;
    if (parts.len == 1) return &parts[0];
    return &parts[partOf(pt.zcu, try Identity.ofNav(pt, nav))];
}

/// Takes `part` for this thread and handles what other threads asked of it meanwhile.
/// The caller must not hold another part.
fn acquire(pt: Zcu.PerThread, part: *Part) link.Error!LlvmObject.Ptr {
    const io = pt.zcu.comp.io;
    part.mutex.lockUncancelable(io);
    errdefer part.mutex.unlock(io);
    const object = part.object.?;
    object.tid = pt.tid;

    assert(part.batch.items.len == 0);
    {
        part.pending_mutex.lockUncancelable(io);
        defer part.pending_mutex.unlock(io);
        std.mem.swap(std.ArrayList(Request), &part.pending, &part.batch);
    }
    defer part.batch.clearRetainingCapacity();
    for (part.batch.items) |request| switch (request) {
        .uav => |uav| _ = try object.lowerUavRef(uav.val, uav.@"align", uav.@"addrspace"),
        .enum_tag_name => |ty| _ = try object.getEnumTagNameFunction(.fromInterned(ty)),
        .is_named_enum_value => |ty| _ = try object.getIsNamedEnumValueFunction(.fromInterned(ty)),
        .container_type => |update| try object.updateContainerType(pt, update.ty, update.success),
    };
    return object;
}

fn release(pt: Zcu.PerThread, part: *Part) void {
    part.mutex.unlock(pt.zcu.comp.io);
}

/// Leaves `request` for `part`. May be called while holding another part.
fn push(zcu: *Zcu, part: *Part, request: Request) Allocator.Error!void {
    const io = zcu.comp.io;
    part.pending_mutex.lockUncancelable(io);
    defer part.pending_mutex.unlock(io);
    try part.pending.append(zcu.gpa, request);
}

/// Asks the part that owns `identity` for a definition.
pub fn requestDefinition(zcu: *Zcu, identity: u64, request: Request) Allocator.Error!void {
    assert(zcu.llvm_parts.len > 1);
    return push(zcu, &zcu.llvm_parts[partOf(zcu, identity)], request);
}

pub fn updateFunc(
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    air: *const Air,
    liveness: *const ?Air.Liveness,
) link.Error!void {
    dev.check(.llvm_backend);
    const part = try partOfNav(pt, pt.zcu.funcInfo(func_index).owner_nav);
    const object = try acquire(pt, part);
    defer release(pt, part);
    return object.updateFunc(pt, func_index, air, liveness);
}

pub fn updateNav(pt: Zcu.PerThread, nav: InternPool.Nav.Index) link.Error!void {
    dev.check(.llvm_backend);
    const part = try partOfNav(pt, nav);
    const object = try acquire(pt, part);
    defer release(pt, part);
    return object.updateNav(pt, nav);
}

pub fn updateContainerType(pt: Zcu.PerThread, ty: InternPool.Index, success: bool) link.Error!void {
    dev.check(.llvm_backend);
    const zcu = pt.zcu;
    if (zcu.llvm_parts.len == 1) {
        const part = &zcu.llvm_parts[0];
        const object = try acquire(pt, part);
        defer release(pt, part);
        return object.updateContainerType(pt, ty, success);
    }
    // Any part may use the type. Do not wait for threads that are busy lowering functions.
    for (zcu.llvm_parts) |*part| {
        try push(zcu, part, .{ .container_type = .{ .ty = ty, .success = success } });
    }
}

/// Called once per update, after analysis and all other calls, on the main thread.
pub fn updateExports(pt: Zcu.PerThread, exports: []const Zcu.Export.Index) link.Error!void {
    dev.check(.llvm_backend);
    const zcu = pt.zcu;
    if (zcu.llvm_parts.len == 1) {
        const part = &zcu.llvm_parts[0];
        const object = try acquire(pt, part);
        defer release(pt, part);
        return object.updateExports(exports);
    }

    // `Object` drops a weak export if its module already exports the name, and lets a strong one
    // replace it. Exports of one name can be in different parts, so choose here: the strong export,
    // else the first.
    var chosen: std.array_hash_map.Auto(InternPool.NullTerminatedString, Zcu.Export.Index) = .empty;
    defer chosen.deinit(zcu.gpa);
    try chosen.ensureUnusedCapacity(zcu.gpa, exports.len);
    for (exports) |export_index| {
        const opts = export_index.ptr(zcu).opts;
        const gop = chosen.getOrPutAssumeCapacity(opts.name);
        if (!gop.found_existing or opts.linkage == .strong) gop.value_ptr.* = export_index;
    }

    for (chosen.values()) |export_index| {
        const part = switch (export_index.ptr(zcu).exported) {
            .nav => |nav| try partOfNav(pt, nav),
            .uav => |uav| &zcu.llvm_parts[partOf(zcu, try Identity.ofValue(pt, uav))],
        };
        const object = try acquire(pt, part);
        defer release(pt, part);
        try object.updateExports(&.{export_index});
    }
}

/// The names under which the ZCU exports something. These are the symbols of the parts that code
/// outside them may refer to, which a thin link has to be told (`-fllvm-split=thin`): everything else
/// the parts share is hidden (`Object.setUnexportedLinkage`), but so is a hidden export.
///
/// Includes exports that `updateExports` dropped; a name that no part defines does no harm.
pub fn exportNames(zcu: *const Zcu, arena: Allocator) Allocator.Error![]const [:0]const u8 {
    const ip = &zcu.intern_pool;
    var count: usize = zcu.single_exports.count();
    for (zcu.multi_exports.values()) |range| count += range.len;
    const names = try arena.alloc([:0]const u8, count);
    var next: usize = 0;
    for (zcu.single_exports.values()) |index| {
        names[next] = index.ptr(zcu).opts.name.toSlice(ip);
        next += 1;
    }
    for (zcu.multi_exports.values()) |range| {
        for (zcu.all_exports.items[range.index..][0..range.len]) |*exported| {
            names[next] = exported.opts.name.toSlice(ip);
            next += 1;
        }
    }
    assert(next == count);
    return names;
}

/// Handles every outstanding request, so that each part can be flushed on its own, in parallel with
/// the others. Called before flush, when no other thread uses the parts.
pub fn finish(pt: Zcu.PerThread) link.Error!void {
    dev.check(.llvm_backend);
    const zcu = pt.zcu;
    var any_pending = true;
    while (any_pending) { // ends: a thing is only requested by a part that first mentions it
        any_pending = false;
        for (zcu.llvm_parts) |*part| {
            if (part.pending.items.len == 0) continue;
            any_pending = true;
            _ = try acquire(pt, part);
            release(pt, part);
        }
    }

    const wants_error_names = for (zcu.llvm_parts) |*part| {
        if (part.object.?.error_name_table != .none) break true;
    } else false;
    if (wants_error_names) _ = try zcu.llvm_parts[0].object.?.getErrorNameTable();

    // The last point at which a name is made up. `Compilation.flush` is already running.
    if (zcu.sema.config.llvm_name_clash) try zcu.llvm_parts[0].object.?.debugNameClash();
}
