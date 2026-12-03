//! Per-thread counters for semantic analysis (see issues #2 and #11).
//!
//! One instance lives in each `Zcu.SemaThread`, so threads never write the same cache line.
//! Printed by `--debug-sema-stats`. All fields are plain integers: only the owning thread
//! writes them, and they are summed after the analysis threads have stopped.

const std = @import("std");
const assert = std.debug.assert;
const InternPool = @import("InternPool.zig");

const SemaStats = @This();

const kind_count = @typeInfo(InternPool.AnalUnit.Kind).@"enum".field_names.len;

/// Units analyzed, per `AnalUnit.Kind`.
units: [kind_count]u64 align(std.atomic.cache_line) = @splat(0),
/// Wall time spent analyzing, per kind, including nested units.
unit_ns: [kind_count]u64 = @splat(0),
generic_instances: u64 = 0,
anon_types: u64 = 0,
/// `beginUnit` calls in the parallel path.
claims: u64 = 0,
/// Claims that had to wait for another thread.
claim_waits: u64 = 0,
claim_wait_ns: u64 = 0,
/// The waits among `claim_waits` that began while some unit was ready and unclaimed, and their
/// whole duration (issue #11, change 3: a spare worker could have run that unit). Whether one
/// stayed ready during the wait is not known, so the time is an upper bound.
claim_waits_ready: u64 = 0,
claim_wait_ready_ns: u64 = 0,
/// Units retried in the serial tail.
deferrals: u64 = 0,
/// Waits for a type or file another thread is still building.
wip_waits: u64 = 0,
/// Time spent waiting for a ready unit, including for the lock on the ready queue.
idle_ns: u64 = 0,
/// Codegen tasks that ran on the analysis thread because the pool was full.
inline_codegen: u64 = 0,
/// `beginUnit` calls answered by the lock-free done bit (issue #11, change 1).
done_fast: u64 = 0,
/// Time spent waiting to acquire each shared lock (issue #11). Only counted with
/// `--debug-sema-stats`, so the clock reads cost nothing otherwise.
graph_lock_ns: u64 = 0,
side_lock_ns: u64 = 0,

comptime {
    assert(kind_count == 7);
    assert(@alignOf(SemaStats) >= std.atomic.cache_line);
}

pub fn add(total: *SemaStats, other: *const SemaStats) void {
    const info = @typeInfo(SemaStats).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        const dst = &@field(total, name);
        const src = @field(other, name);
        switch (@typeInfo(T)) {
            .array => for (dst, src) |*d, s| {
                d.* += s;
            },
            else => dst.* += src,
        }
    }
}

pub fn print(stats: *const SemaStats, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("kind              units         ms\n");
    inline for (@typeInfo(InternPool.AnalUnit.Kind).@"enum".field_names, 0..) |name, i| {
        try w.print("{s: <16} {d: >7} {d: >10.1}\n", .{
            name, stats.units[i], @as(f64, @floatFromInt(stats.unit_ns[i])) / std.time.ns_per_ms,
        });
    }
    const info = @typeInfo(SemaStats).@"struct";
    inline for (info.field_names, info.field_types) |name, T| {
        if (@typeInfo(T) == .array) continue;
        try w.print("{s: <18} {d}\n", .{ name, @field(stats, name) });
    }
}

test add {
    var a: SemaStats = .{};
    var b: SemaStats = .{};
    a.units[1] = 2;
    b.units[1] = 3;
    b.claims = 7;
    a.add(&b);
    try std.testing.expectEqual(@as(u64, 5), a.units[1]);
    try std.testing.expectEqual(@as(u64, 7), a.claims);
}
