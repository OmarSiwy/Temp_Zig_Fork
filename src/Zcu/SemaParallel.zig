//! Parallel semantic analysis: per-thread analysis state, unit claims, the worker loop and
//! deferral. See issues #4 (per-thread state, deferral), #7 (workers) and #3 (analysis order).
//!
//! With `Config.threads == 1` none of the locking paths here run: `State.active` stays false and
//! every function returns early, so the single-threaded compiler behaves exactly as upstream.
//!
//! Lock order, outermost first:
//!   `wait_mutex` -> `claim_mutex` -> `side_mutex`
//! Every lock is a leaf with respect to analysis: no thread claims a unit, waits for a unit or
//! starts code generation while it holds one of them.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const log = std.log.scoped(.sema_parallel);

const Zcu = @import("../Zcu.zig");
const InternPool = @import("../InternPool.zig");
const AnalUnit = InternPool.AnalUnit;
const Compilation = @import("../Compilation.zig");
const SemaStats = @import("../SemaStats.zig");
const Type = @import("../Type.zig");

/// Requested by the user on the command line.
pub const Config = struct {
    /// Number of analysis threads. 1 means upstream's single-threaded path.
    threads: u32 = 1,
    /// Use the order-independent rules (hash names, seeded error names, retried quotas) even with
    /// one thread. Set when the thread count was chosen automatically, so that what compiles does
    /// not depend on how many CPUs the host has.
    order_independent: bool = false,
    /// Order in which ready units are picked. Anything but `.default` is a debugging aid (#3).
    order: Order = .default,
    /// Debugging aid (#4): defer every Nth unit, to test that a retry leaves nothing behind.
    defer_every: u32 = 0,
    /// Print `SemaStats` after each update.
    stats: bool = false,
    /// Later incremental updates use workers only when at least this many units are outdated
    /// after the ZIR diff (#10). Waking workers costs more than re-analyzing a few units.
    parallel_update_min: u32 = 256,
    /// `-freproducible` / `-fno-reproducible` (#12). `null` means: on when the output path
    /// supports it, analysis uses N > 1 threads, and the build is not incremental.
    reproducible: ?bool = null,
    /// `--name-hash-seed` (#8): changes every content hash in a made-up name, to get out of a
    /// hash collision that `Zcu.NameClashTable` reported.
    name_hash_seed: u64 = 0,
    /// Debugging aid (#8): give every reified type the same `type_hash`, to test that
    /// `Sema.checkReified` notices. Only Debug compilers have that check, and this option.
    reify_hash_collide: bool = false,
    /// Debugging aid (#8): with several LLVM parts, make up one symbol name for two things while
    /// the parts are flushed, to test that a clash found that late is an error and leaves no
    /// output. Only compilers with debug extensions have this option.
    llvm_name_clash: bool = false,
};

/// One switch per output path with a fixed order (#12). Turn one off if its check fails.
/// `-fno-reproducible` does the same for one build.
pub const reproducible_enabled = struct {
    /// The LLVM backend, linked by LLD (ELF, COFF, Wasm) or by the old Mach-O linker. Rests on
    /// every LLVM part being sorted before it is compiled (`ZigLLVMLinkParts`, `sortModule`).
    /// Checks: `test/llvm_parts/run.sh` ("same bytes on every run"), `ci/macho-repro.sh`.
    pub const llvm = false;
    /// A self-hosted backend with the new ELF linker, for a static, stripped, non-PIE executable.
    /// Rests on `Elf2.canonicalize`, `Elf2.sortSymtab`, `Elf2.sortShdrs` and the held link inputs
    /// of `link.Queue`. Check: `test/elf_repro/run.sh`.
    /// Off in the 0.17.1 port: `Elf2.canonicalize` and the sorting at flush were not ported.
    pub const elf2_static = false;
    /// The same with a `.dynamic` section: a dynamic executable, a PIE (static or dynamic) and a
    /// shared library. Needs `elf2_static`. Rests on `Elf2.rebuildDynamic`, which builds the tables
    /// of dynamic linking again at flush, and on `Elf2.sortDynamic`. Off until the dynamic checks of
    /// `test/elf_repro/run.sh` pass with it on; while it is off they skip themselves.
    pub const elf2_dynamic = false;
};

/// Whether this configuration can put its output into an order that does not depend on thread
/// timing (#12). An explicit `-freproducible` is an error where it cannot, and the default of the
/// flag (`Zcu.initAfterCompilation`) is on only where it can.
///
/// Not covered, whatever the switches say:
/// * incremental builds (the callers check that);
/// * the new ELF linker with anything dynamic, a PIE included, while `elf2_dynamic` is off. With it
///   on, what is left: the alignment of `.bss` stays raised by a copy relocation that was dropped
///   again, and an undefined symbol keeps the type of whoever referred to it first;
/// * the new ELF linker with debug information, relocatables and archives;
/// * the old ELF linker, the COFF and Wasm linkers, and the new Mach-O linker;
/// * error names that exist only at comptime, whose integers depend on analysis order
///   (difference 1 in doc/parallel-sema.md).
pub fn reproducibleSupported(config: *const Compilation.Config, ofmt: std.Target.ObjectFormat) bool {
    if (ofmt == .c) return true;
    if (config.use_llvm) {
        if (!reproducible_enabled.llvm) return false;
        if (config.use_lld) return true;
        return ofmt == .macho and !config.use_new_linker;
    }
    if (!reproducible_enabled.elf2_static) return false;
    if (ofmt != .elf or !config.use_new_linker) return false;
    if (config.debug_format != .strip) return false;
    return switch (config.output_mode) {
        .Obj => false,
        .Exe => reproducible_enabled.elf2_dynamic or (config.link_mode == .static and !config.pie),
        .Lib => reproducible_enabled.elf2_dynamic and config.link_mode == .dynamic,
    };
}

pub const Order = union(enum) {
    default,
    reverse,
    shuffle: u64,

    pub fn parse(text: []const u8) ?Order {
        if (std.mem.eql(u8, text, "default")) return .default;
        if (std.mem.eql(u8, text, "reverse")) return .reverse;
        if (std.mem.cutPrefix(u8, text, "shuffle:")) |seed| {
            return .{ .shuffle = std.fmt.parseInt(u64, seed, 10) catch return null };
        }
        return null;
    }
};

/// Analysis state owned by exactly one thread id.
pub const Thread = struct {
    /// Units this thread is analyzing, outermost first. Replaces upstream's global
    /// `Zcu.analysis_in_progress`; dependency-loop errors walk this stack.
    in_progress: std.array_hash_map.Auto(AnalUnit, ?*const Zcu.DependencyReason) align(std.atomic.cache_line) = .empty,
    prog_node: std.Progress.Node = .none,
    timer: ?Compilation.Timer = null,
    /// Set when the unit on top of the stack must be retried in the serial tail instead of
    /// failing. Stays set while the stack unwinds; cleared when this thread's stack is empty.
    deferring: bool = false,
    /// The unit this thread is blocked on. Guarded by `State.wait_mutex`.
    waiting_on: ?AnalUnit = null,
    /// Set while this thread sleeps on `wake` until `sleeping_on` has no owner, so that ending a
    /// unit wakes only the threads that want it (#11). Guarded by `State.claim_mutex`.
    sleeping_on: ?AnalUnit = null,
    wake: Io.Condition = .init,
    /// Counts units ended on this thread, for `Config.defer_every`.
    defer_counter: u32 = 0,
    /// Units queued by this thread while it was building a type (#6). They are claimed as
    /// `.held` so no other thread starts them before the type is finished.
    held: std.ArrayList(AnalUnit) = .empty,
    /// Calls from one generic instance to another seen by this thread (#5, part 3). Before the
    /// serial tail, stored branch quotas are raised along these edges to a fixpoint.
    quota_edges: std.ArrayList(QuotaEdge) = .empty,
    /// Content identities computed by this thread (#8). Keys are immutable, so entries never
    /// go stale within an update; `beginUpdate` drops them, because a later update can move the
    /// ZIR instructions they were computed from.
    identities: Zcu.Identity.Cache = .empty,
    pending: Pending = .{},
    stats: SemaStats = .{},

    comptime {
        assert(@alignOf(Thread) >= std.atomic.cache_line);
    }

    fn deinit(t: *Thread, gpa: Allocator) void {
        t.in_progress.deinit(gpa);
        t.held.deinit(gpa);
        t.quota_edges.deinit(gpa);
        t.identities.deinit(gpa);
        t.pending.deinit(gpa);
        t.* = undefined;
    }
};

/// Dependencies and references found by the units on one thread's stack, not yet in the shared
/// tables (issue #11, change 5). `endUnit` applies a unit's entries under one `side_mutex` hold,
/// before it gives up the claim.
///
/// Only the unit on top of the stack adds entries, and a unit ends before the one below it
/// continues. So the entries of the unit which ends are always at the end of each list.
///
/// The delay cannot change which units are found outdated. While workers run, a walk over the
/// dependents of a unit skips every unit that is neither outdated nor potentially outdated, and a
/// claimed unit is neither, from `beginUnit` until the workers stop. References are read only after
/// analysis.
pub const Pending = struct {
    deps: std.ArrayList(Dep) = .empty,
    unit_refs: std.ArrayList(UnitRef) = .empty,
    type_refs: std.ArrayList(TypeRef) = .empty,

    pub const Dep = struct { unit: AnalUnit, dependee: InternPool.Dependee };
    pub const UnitRef = struct {
        unit: AnalUnit,
        referenced: AnalUnit,
        src: Zcu.LazySrcLoc,
        /// Already in `Zcu.inline_reference_frames`: frames are not buffered.
        inline_frame: Zcu.InlineReferenceFrame.Index.Optional,
    };
    pub const TypeRef = struct { unit: AnalUnit, referenced: InternPool.Index, src: Zcu.LazySrcLoc };

    fn deinit(p: *Pending, gpa: Allocator) void {
        p.deps.deinit(gpa);
        p.unit_refs.deinit(gpa);
        p.type_refs.deinit(gpa);
    }

    fn assertEmpty(p: *const Pending) void {
        assert(p.deps.items.len == 0);
        assert(p.unit_refs.items.len == 0);
        assert(p.type_refs.items.len == 0);
    }

    /// Index of the first entry of `unit`, whose entries are the last ones in `items`.
    fn firstOf(comptime T: type, items: []const T, unit: AnalUnit) usize {
        var first = items.len;
        while (first > 0 and items[first - 1].unit == unit) first -= 1;
        return first;
    }
};

/// One bit per unit: "finished successfully during this update" (issue #11, change 1). Read with
/// one acquire load and no lock, so `beginUnit` on a finished unit never touches `claim_mutex`.
/// Set as the last step of `endUnit`, after the claim entry, and never cleared while workers run.
/// The claim table stays the source of truth; Debug builds check both agree.
pub const DoneBits = struct {
    /// Per unit kind, indexed by the top 16 bits of the unit id (which hold the thread id).
    /// Each segment covers 2^16 ids; segments are installed once with a compare-and-swap and
    /// never move, so a reader needs no lock.
    kinds: [kind_count]?*[seg_count]std.atomic.Value(?*Segment) = @splat(null),

    const kind_count = @typeInfo(AnalUnit.Kind).@"enum".field_names.len;
    const seg_count = 1 << 16;
    const Segment = [(1 << 16) / 64]std.atomic.Value(u64);

    fn init(d: *DoneBits, gpa: Allocator) Allocator.Error!void {
        for (&d.kinds) |*k| {
            const table = try gpa.create([seg_count]std.atomic.Value(?*Segment));
            @memset(table, .init(null));
            k.* = table;
        }
    }

    fn deinit(d: *DoneBits, gpa: Allocator) void {
        for (&d.kinds) |*k| {
            const table = k.* orelse continue;
            for (table) |*slot| if (slot.raw) |seg| gpa.destroy(seg);
            gpa.destroy(table);
            k.* = null;
        }
    }

    pub fn isDone(d: *const DoneBits, unit: AnalUnit) bool {
        const table = d.kinds[@backingInt(unit.kind)] orelse return false;
        const seg = table[unit.id >> 16].load(.acquire) orelse return false;
        const bit: u6 = @truncate(unit.id);
        return seg[(unit.id & 0xffff) / 64].load(.acquire) & (@as(u64, 1) << bit) != 0;
    }

    pub fn setDone(d: *DoneBits, gpa: Allocator, unit: AnalUnit) Allocator.Error!void {
        const table = d.kinds[@backingInt(unit.kind)].?;
        const slot = &table[unit.id >> 16];
        const seg = slot.load(.acquire) orelse seg: {
            const fresh = try gpa.create(Segment);
            @memset(fresh, .init(0));
            if (slot.cmpxchgStrong(null, fresh, .acq_rel, .acquire)) |winner| {
                gpa.destroy(fresh); // another thread installed it first
                break :seg winner.?;
            }
            break :seg fresh;
        };
        const bit: u6 = @truncate(unit.id);
        _ = seg[(unit.id & 0xffff) / 64].fetchOr(@as(u64, 1) << bit, .release);
    }
};

pub const QuotaEdge = struct { caller: InternPool.Index, callee: InternPool.Index };

pub const ClaimState = enum(u8) {
    /// Queued while its owner was building a type. Released when the type is finished.
    held,
    /// Taken from the ready set by its owner, which will analyze it next.
    picked,
    running,
    done_ok,
    done_failed,
    /// Will be retried in the serial tail.
    deferred,
};

pub const Claim = struct {
    state: ClaimState,
    owner: Zcu.PerThread.Id,
};

pub const State = struct {
    // Layout: the fields with an alignment each start a cache line, so the three locks do not share
    // one with each other, with the linker's cache, or with whatever `Zcu` holds before this struct.
    // The compiler orders the other fields itself (by alignment, with the LLVM and x86_64
    // backends), so the grouping below is for the reader. The fields that are only read while
    // workers run can still share a line with the counters the graph lock guards.

    config: Config align(std.atomic.cache_line) = .{},
    /// One per thread id. Allocated in `init`.
    threads: []Thread = &.{},
    /// True only while worker threads run. Every lock below is skipped while false.
    active: bool = false,
    /// True when results must not depend on analysis order (#5): parallel builds and shuffled order.
    order_independent: bool = false,
    /// True while the serial tail re-runs deferred units.
    in_serial_tail: bool = false,
    reproducible_resolved: bool = false,
    /// Lock-free "finished" bits, valid while workers run (#11).
    done_bits: DoneBits = .{},

    /// Guards `claims`, `deferred`, `in_flight`, `done`, `rng`, and `Zcu.outdated`,
    /// `Zcu.potentially_outdated` and `Zcu.outdated_ready` while `active`.
    claim_mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    /// Workers with nothing to do sleep here. Signaled once per unit that becomes ready, and
    /// broadcast when the run is over.
    ready_cond: Io.Condition = .init,
    /// Units that became ready since `claim_mutex` was taken; `unlockClaims` wakes that many
    /// workers. `maxInt` means an unknown number. Guarded by `claim_mutex`.
    ready_added: u32 = 0,
    /// Number of threads with `Thread.sleeping_on` set. Guarded by `claim_mutex`.
    sleepers: u32 = 0,
    claims: std.AutoHashMapUnmanaged(AnalUnit, Claim) = .empty,
    /// Units to retry in the serial tail.
    deferred: std.ArrayList(AnalUnit) = .empty,
    /// Top-level units being analyzed right now.
    in_flight: u32 = 0,
    done: bool = false,
    /// For `Order.shuffle`. Used by `pickReady`.
    rng: std.Random.DefaultPrng = .init(0),

    /// Guards every `Thread.waiting_on`. Taken before `claim_mutex`.
    wait_mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    /// Namespace re-scans on later incremental updates happen once (#10): a thread that finds a
    /// namespace being scanned waits here. Scans never wait for units (rule W1).
    scan_mutex: Io.Mutex = .init,
    scan_cond: Io.Condition = .init,

    /// Guards the tables analysis writes on any thread: failed and transitive-failed units,
    /// compile logs, exports, dependencies, references, global assembly, test functions, the embed
    /// table and time-report counters. A leaf lock.
    side_mutex: Io.Mutex align(std.atomic.cache_line) = .init,

    /// Like `Thread.identities`, for linker code (#8). See `Identity.ofValueInLinker`. Written by
    /// the linker's thread while analysis runs.
    linker_identities: Zcu.Identity.Cache align(std.atomic.cache_line) = .empty,

    comptime {
        assert(@alignOf(State) >= std.atomic.cache_line);
    }

    /// `Zcu.initAfterCompilation` calls this once. (Upstream master calls it from `Zcu.reset`
    /// before every non-incremental update, which 0.17.1 does not have; dropping the threads of a
    /// previous call here keeps that safe.)
    pub fn init(s: *State, gpa: Allocator, config: Config, thread_ids: usize) Allocator.Error!void {
        for (s.threads) |*t| t.deinit(gpa);
        gpa.free(s.threads);
        s.threads = &.{};
        s.config = config;
        s.threads = try gpa.alloc(Thread, thread_ids);
        for (s.threads) |*t| t.* = .{};
        s.rng = .init(switch (config.order) {
            .shuffle => |seed| seed,
            else => 0,
        });
        s.order_independent = config.order_independent or config.threads > 1 or config.order != .default;
    }

    /// Whether output tables are sorted at flush (#12). Set by `Zcu.initAfterCompilation`.
    pub fn reproducible(s: *const State) bool {
        return s.reproducible_resolved;
    }

    pub fn deinit(s: *State, gpa: Allocator) void {
        for (s.threads) |*t| t.deinit(gpa);
        gpa.free(s.threads);
        s.threads = &.{};
        s.linker_identities.deinit(gpa);
        s.claims.deinit(gpa);
        s.deferred.deinit(gpa);
        s.done_bits.deinit(gpa);
    }
};

/// The thread id of the analysis worker running on this OS thread. Analysis code that has no
/// `PerThread` at hand (the queueing functions on `Zcu`) uses it.
threadlocal var current_tid: Zcu.PerThread.Id = .main;

fn nsSince(io: Io, start: Io.Timestamp) u64 {
    const ns = start.untilNow(io, .awake).nanoseconds;
    return if (ns < 0) 0 else @intCast(ns);
}

/// Called at the start of every update, before any other thread runs (#8).
pub fn beginUpdate(zcu: *Zcu) void {
    for (zcu.sema.threads) |*t| t.identities.clearRetainingCapacity();
    zcu.sema.linker_identities.clearRetainingCapacity();
    zcu.intern_pool.name_clashes.update = zcu.generation;
}

pub fn thread(zcu: *Zcu, tid: Zcu.PerThread.Id) *Thread {
    return &zcu.sema.threads[@backingInt(tid)];
}

// ---------------------------------------------------------------------------------------------
// Locks used from other files. Each is a no-op unless worker threads are running.

pub fn lockSide(zcu: *Zcu) void {
    if (!zcu.sema.active) return;
    const io = zcu.comp.io;
    if (!zcu.sema.config.stats) return zcu.sema.side_mutex.lockUncancelable(io);
    if (zcu.sema.side_mutex.tryLock()) return;
    const start: Io.Timestamp = .now(io, .awake);
    zcu.sema.side_mutex.lockUncancelable(io);
    thread(zcu, current_tid).stats.side_lock_ns += nsSince(io, start);
}
pub fn unlockSide(zcu: *Zcu) void {
    if (zcu.sema.active) zcu.sema.side_mutex.unlock(zcu.comp.io);
}
pub fn lockGraph(zcu: *Zcu) void {
    if (zcu.sema.active) lockClaims(zcu);
}
pub fn unlockGraph(zcu: *Zcu) void {
    if (zcu.sema.active) unlockClaims(zcu);
}

fn lockClaims(zcu: *Zcu) void {
    const s = &zcu.sema;
    assert(s.active);
    const io = zcu.comp.io;
    if (!s.config.stats) return s.claim_mutex.lockUncancelable(io);
    if (s.claim_mutex.tryLock()) return;
    const start: Io.Timestamp = .now(io, .awake);
    s.claim_mutex.lockUncancelable(io);
    thread(zcu, current_tid).stats.graph_lock_ns += nsSince(io, start);
}

/// Releases `claim_mutex`, then wakes one idle worker for each unit that became ready under it.
fn unlockClaims(zcu: *Zcu) void {
    const s = &zcu.sema;
    const io = zcu.comp.io;
    const added = s.ready_added;
    s.ready_added = 0;
    s.claim_mutex.unlock(io);
    // After the unlock, so a woken worker does not run straight into the held mutex. No wakeup is
    // lost: a worker checks the ready set under the mutex before it sleeps.
    if (added >= s.threads.len) {
        s.ready_cond.broadcast(io);
    } else for (0..added) |_| s.ready_cond.signal(io);
}

/// Notes that an unknown number of units may become ready under the graph lock the caller holds.
pub fn noteManyReady(zcu: *Zcu) void {
    if (zcu.sema.active) zcu.sema.ready_added = std.math.maxInt(u32);
}

/// Wakes the threads waiting for `unit`, which no longer has an owner. Caller holds `claim_mutex`.
fn wakeSleepers(zcu: *Zcu, unit: AnalUnit) void {
    const s = &zcu.sema;
    if (s.sleepers == 0) return;
    for (s.threads) |*t| {
        const want = t.sleeping_on orelse continue;
        if (want == unit) t.wake.signal(zcu.comp.io);
    }
}

/// Whether `unit` has a recorded failure. Locks `side_mutex` while workers run, because other
/// threads may be inserting into the same maps.
pub fn unitFailed(zcu: *Zcu, unit: AnalUnit) bool {
    lockSide(zcu);
    defer unlockSide(zcu);
    return zcu.failed_analysis.contains(unit) or zcu.transitive_failed_analysis.contains(unit);
}

pub fn isTestFunction(zcu: *Zcu, nav: InternPool.Nav.Index) bool {
    lockSide(zcu);
    defer unlockSide(zcu);
    return zcu.test_functions.contains(nav);
}

// ---------------------------------------------------------------------------------------------
// Per-thread stack (#4)

pub fn enterUnit(pt: Zcu.PerThread, unit: AnalUnit, reason: ?*const Zcu.DependencyReason) Allocator.Error!void {
    const t = thread(pt.zcu, pt.tid);
    try t.in_progress.putNoClobber(pt.zcu.gpa, unit, reason);
}

pub fn leaveUnit(pt: Zcu.PerThread, unit: AnalUnit) void {
    const t = thread(pt.zcu, pt.tid);
    assert(t.in_progress.swapRemove(unit));
}

pub fn onMyStack(pt: Zcu.PerThread, unit: AnalUnit) bool {
    return thread(pt.zcu, pt.tid).in_progress.contains(unit);
}

pub fn isDeferring(pt: Zcu.PerThread) bool {
    return thread(pt.zcu, pt.tid).deferring;
}

/// Whether units that depend on a unit which just failed must be analyzed again. Normally that is so
/// if it did not fail last time. A deferred unit has not settled anything: its dependents must run
/// again, reach it, and be deferred too, so that the serial tail repairs all of them (#10).
pub fn failureInvalidates(pt: Zcu.PerThread, prev_failed: bool) bool {
    return !prev_failed or isDeferring(pt);
}

/// Marks the unit on top of this thread's stack, and every unit below it, for a retry in the
/// serial tail. Returns `error.AnalysisFail` so the existing failure path unwinds the stack.
pub fn deferTop(pt: Zcu.PerThread) error{AnalysisFail} {
    markDeferring(pt);
    return error.AnalysisFail;
}

/// Like `deferTop`, for callers inside `Sema` that return through `Sema.failTransitive`.
pub fn markDeferring(pt: Zcu.PerThread) void {
    assert(!pt.zcu.sema.in_serial_tail);
    const t = thread(pt.zcu, pt.tid);
    if (!t.deferring) log.debug("thread {d}: deferring", .{@backingInt(pt.tid)});
    t.deferring = true;
}

/// Where to put a dependency or reference of `unit`, or `null` to write the shared table directly:
/// no workers run, or `unit` is not the one this thread is analyzing. The second case is the type
/// unit taken by `claimImplicit`, which is settled in the middle of the analysis of its value.
pub fn pendingFor(zcu: *Zcu, unit: AnalUnit) ?*Pending {
    if (!zcu.sema.active) return null;
    const t = thread(zcu, current_tid);
    const stack = t.in_progress.keys();
    if (stack.len == 0 or stack[stack.len - 1] != unit) return null;
    return &t.pending;
}

/// Applies the buffered entries of `unit` in the order they were added. Caller still owns the claim
/// and holds no lock. The entries are gone afterwards, even on failure.
fn flushPending(pt: Zcu.PerThread, unit: AnalUnit) Allocator.Error!void {
    const zcu = pt.zcu;
    const p = &thread(zcu, pt.tid).pending;
    const first_dep = Pending.firstOf(Pending.Dep, p.deps.items, unit);
    const first_unit_ref = Pending.firstOf(Pending.UnitRef, p.unit_refs.items, unit);
    const first_type_ref = Pending.firstOf(Pending.TypeRef, p.type_refs.items, unit);
    const deps = p.deps.items[first_dep..];
    const unit_refs = p.unit_refs.items[first_unit_ref..];
    const type_refs = p.type_refs.items[first_type_ref..];
    if (deps.len == 0 and unit_refs.len == 0 and type_refs.len == 0) return;
    defer {
        p.deps.shrinkRetainingCapacity(first_dep);
        p.unit_refs.shrinkRetainingCapacity(first_unit_ref);
        p.type_refs.shrinkRetainingCapacity(first_type_ref);
    }

    lockSide(zcu);
    defer unlockSide(zcu);
    for (deps) |d| try pt.addDependencyInner(d.unit, d.dependee);
    for (unit_refs) |r| try zcu.addUnitReferenceInner(r.unit, r.referenced, r.src, r.inline_frame);
    for (type_refs) |r| try zcu.addTypeReferenceInner(r.unit, r.referenced, r.src);
}

/// For `Zcu.resetUnit`: an entry added before the reset must not be applied after it.
pub fn assertNothingPending(zcu: *Zcu, unit: AnalUnit) void {
    if (!std.debug.runtime_safety or !zcu.sema.active) return;
    const p = &thread(zcu, current_tid).pending;
    for (p.deps.items) |d| assert(d.unit != unit);
    for (p.unit_refs.items) |r| assert(r.unit != unit);
    for (p.type_refs.items) |r| assert(r.unit != unit);
}

// ---------------------------------------------------------------------------------------------
// Claims (#7)

pub const BeginResult = union(enum) {
    /// Run the upstream logic: decide whether the unit is outdated. The claim mutex is held while
    /// workers run; `Begin.decide` releases it.
    check,
    /// Another thread analyzed the unit during this update.
    settled_ok,
    settled_failed,
};

pub const Begin = struct {
    pt: Zcu.PerThread,
    unit: AnalUnit,
    result: BeginResult,
    locked: bool,
    claimed: bool = false,

    /// Records the upstream decision. While workers run, this thread now owns the unit whether
    /// or not it was outdated: a unit that is not outdated may still be unresolved (units reached
    /// lazily, such as `memoized_state`, are never queued), and the upstream "already resolved?"
    /// check reads state that its analysis writes piece by piece. Without the claim a second thread
    /// can see the first piece written, return early, and read the rest before it is set.
    pub fn decide(b: *Begin, was_outdated: bool) Allocator.Error!void {
        const zcu = b.pt.zcu;
        if (was_outdated and shouldForceDefer(b.pt)) thread(zcu, b.pt.tid).deferring = true;
        if (!b.locked) {
            b.claimed = was_outdated;
            return;
        }
        defer {
            b.locked = false;
            unlockGraph(zcu);
        }
        try zcu.sema.claims.put(zcu.gpa, b.unit, .{ .state = .running, .owner = b.pt.tid });
        thread(zcu, b.pt.tid).stats.claims += 1;
        b.claimed = true;
    }

    /// Releases the claim mutex without deciding, on an error path.
    pub fn abandon(b: *Begin) void {
        if (b.locked) {
            b.locked = false;
            unlockGraph(b.pt.zcu);
        }
    }

    /// Ends the unit if this thread claimed it. Call exactly once, after analysis.
    pub fn end(b: *Begin, failed: bool) void {
        if (b.claimed) endUnit(b.pt, b.unit, failed);
    }
};

/// Starts the claim protocol for `unit`. While workers run, returns with the claim mutex held
/// (`.check`), or after waiting for another thread to finish the unit (`.settled_*`).
pub fn beginUnit(pt: Zcu.PerThread, unit: AnalUnit) (Allocator.Error || error{AnalysisFail})!Begin {
    const zcu = pt.zcu;
    const s = &zcu.sema;
    if (!s.active) {
        if (s.claims.count() != 0) {
            if (s.claims.get(unit)) |entry| {
                assert(entry.state == .deferred);
                return deferTop(pt);
            }
        }
        return .{ .pt = pt, .unit = unit, .result = .check, .locked = false };
    }

    // Fast path (#11, change 1): a unit finished during this run answers without any lock.
    if (s.done_bits.isDone(unit)) {
        thread(zcu, pt.tid).stats.done_fast += 1;
        if (std.debug.runtime_safety) assertDoneInTable(zcu, unit);
        return .{ .pt = pt, .unit = unit, .result = .settled_ok, .locked = false };
    }

    releaseHeld(pt);
    lockClaims(zcu);
    while (true) { // ends: the unit has no owner, or is settled, or `waitFor` defers this thread
        const entry = s.claims.get(unit) orelse break;
        switch (entry.state) {
            .held, .picked => if (entry.owner == pt.tid) break,
            .running => assert(entry.owner != pt.tid), // callers check `onMyStack` first
            .done_ok => {
                unlockClaims(zcu);
                return .{ .pt = pt, .unit = unit, .result = .settled_ok, .locked = false };
            },
            .done_failed => {
                unlockClaims(zcu);
                return .{ .pt = pt, .unit = unit, .result = .settled_failed, .locked = false };
            },
            .deferred => {
                unlockClaims(zcu);
                return deferTop(pt);
            },
        }
        // Owned by another thread.
        unlockClaims(zcu);
        try waitFor(pt, unit);
        lockClaims(zcu);
    }
    return .{ .pt = pt, .unit = unit, .result = .check, .locked = true };
}

fn ownerIfRunning(s: *State, unit: AnalUnit) ?Zcu.PerThread.Id {
    const entry = s.claims.get(unit) orelse return null;
    return switch (entry.state) {
        .held, .picked, .running => entry.owner,
        .done_ok, .done_failed, .deferred => null,
    };
}

/// Blocks until `unit` is no longer owned by another thread, or defers if waiting would close a
/// cycle of waits (a dependency loop; see #7).
fn waitFor(pt: Zcu.PerThread, unit: AnalUnit) error{AnalysisFail}!void {
    const zcu = pt.zcu;
    const s = &zcu.sema;
    const io = zcu.comp.io;
    const me = thread(zcu, pt.tid);

    // A thread building a type never blocks (rule W1, #6): it defers instead, so a thread
    // waiting for that type can always make progress.
    if (InternPool.wip_depth > 0) return deferTop(pt);
    // Units this thread queued may be what the owner is waiting for.
    releaseHeld(pt);

    {
        s.wait_mutex.lockUncancelable(io);
        defer s.wait_mutex.unlock(io);
        s.claim_mutex.lockUncancelable(io);
        defer s.claim_mutex.unlock(io);
        // Re-read under the locks: the owner seen by the caller may have finished since.
        var t = ownerIfRunning(s, unit) orelse return;
        var steps: usize = 0;
        while (s.threads[@backingInt(t)].waiting_on) |u| : (steps += 1) {
            assert(steps <= s.threads.len); // one hop per thread
            t = ownerIfRunning(s, u) orelse break;
            if (t == pt.tid) return deferTop(pt); // a cycle of waits is a dependency loop
        }
        me.waiting_on = unit;
    }
    defer {
        s.wait_mutex.lockUncancelable(io);
        me.waiting_on = null;
        s.wait_mutex.unlock(io);
    }

    const start: Io.Timestamp = .now(io, .awake);
    me.stats.claim_waits += 1;
    s.claim_mutex.lockUncancelable(io);
    defer s.claim_mutex.unlock(io);
    s.sleepers += 1;
    me.sleeping_on = unit;
    const work_was_ready = s.config.stats and ownerIfRunning(s, unit) != null and anyReady(zcu);
    while (ownerIfRunning(s, unit) != null) me.wake.waitUncancelable(io, &s.claim_mutex);
    me.sleeping_on = null;
    s.sleepers -= 1;
    const waited_ns = nsSince(io, start);
    me.stats.claim_wait_ns += waited_ns;
    if (work_was_ready) {
        me.stats.claim_waits_ready += 1;
        me.stats.claim_wait_ready_ns += waited_ns;
    }
}

/// Whether `pickReady` would find a unit, without picking one: `pickReady` advances the shuffle
/// order, so calling it to measure would change what is measured. Only for `--debug-sema-stats`.
/// Caller holds `claim_mutex`.
fn anyReady(zcu: *Zcu) bool {
    const s = &zcu.sema;
    assert(s.active);
    for (zcu.outdated_ready.funcs.keys()) |func| {
        const unit: AnalUnit = .wrap(.{ .func = func });
        if (!s.claims.contains(unit)) return true;
    }
    for (zcu.outdated_ready.other.keys()) |unit| {
        if (!s.claims.contains(unit)) return true;
    }
    return false;
}

/// Marks `unit` finished. Must be the last thing done for the unit.
pub fn endUnit(pt: Zcu.PerThread, unit: AnalUnit, failed: bool) void {
    const zcu = pt.zcu;
    const s = &zcu.sema;
    const t = thread(zcu, pt.tid);
    t.stats.units[@backingInt(unit.kind)] += 1;
    if (!s.active) {
        // Single-threaded deferral (forced by `--debug-defer-every`, or a branch-quota failure
        // under `--debug-sema-order`): remember the unit so requests for it defer too.
        if (t.deferring) {
            s.claims.put(zcu.gpa, unit, .{ .state = .deferred, .owner = pt.tid }) catch zcu.comp.setAllocFailure();
            s.deferred.append(zcu.gpa, unit) catch zcu.comp.setAllocFailure();
            t.stats.deferrals += 1;
        }
        return;
    }
    // Out of memory here fails the unit, as it would have done in the middle of its analysis.
    const ok = if (flushPending(pt, unit)) !failed else |err| switch (err) {
        error.OutOfMemory => oom: {
            zcu.comp.setAllocFailure();
            break :oom false;
        },
    };
    lockClaims(zcu);
    defer unlockClaims(zcu);
    const entry = s.claims.getPtr(unit).?;
    assert(entry.owner == pt.tid);
    if (t.deferring) {
        entry.state = .deferred;
        s.deferred.append(zcu.gpa, unit) catch zcu.comp.setAllocFailure();
        t.stats.deferrals += 1;
    } else {
        entry.state = if (ok) .done_ok else .done_failed;
    }
    wakeSleepers(zcu, unit);
    // Last step, after the claim entry (#11): a reader that sees the bit sees everything the
    // unit wrote. Failed and deferred units keep going through the table.
    if (ok and !t.deferring) s.done_bits.setDone(zcu.gpa, unit) catch zcu.comp.setAllocFailure();
}

/// The obvious twin of the done-bit fast path: the claim table must agree.
fn assertDoneInTable(zcu: *Zcu, unit: AnalUnit) void {
    const s = &zcu.sema;
    const io = zcu.comp.io;
    s.claim_mutex.lockUncancelable(io);
    defer s.claim_mutex.unlock(io);
    assert(s.claims.get(unit).?.state == .done_ok);
}

/// For a declaration without a type annotation, analyzing its value also settles its type unit
/// (`Zcu.PerThread.analyzeNavVal`). Takes that unit for this thread if it is still outdated and no
/// other thread owns it. If this returns true, call `endUnit` for it once the type is published.
pub fn claimImplicit(pt: Zcu.PerThread, unit: AnalUnit) Allocator.Error!bool {
    const zcu = pt.zcu;
    const s = &zcu.sema;
    lockGraph(zcu);
    defer unlockGraph(zcu);
    if (s.active) {
        if (ownerIfRunning(s, unit)) |owner| {
            if (owner != pt.tid) return false;
        }
    }
    if (!zcu.clearOutdatedState(unit)) return false;
    if (s.active) try s.claims.put(zcu.gpa, unit, .{ .state = .running, .owner = pt.tid });
    return true;
}

/// Called by the queueing functions on `Zcu`. While workers run and this thread is building a
/// type, the unit is claimed as `.held` so other threads cannot start it before the type is
/// complete. Caller holds the graph lock.
pub fn noteQueued(zcu: *Zcu, unit: AnalUnit) void {
    const s = &zcu.sema;
    if (!s.active) return;
    if (InternPool.wip_depth == 0) {
        s.ready_added +|= 1;
        return;
    }
    const tid = current_tid;
    s.claims.put(zcu.gpa, unit, .{ .state = .held, .owner = tid }) catch {
        zcu.comp.setAllocFailure();
        return;
    };
    thread(zcu, tid).held.append(zcu.gpa, unit) catch zcu.comp.setAllocFailure();
}

/// Releases units this thread queued while building types, once it is no longer building one.
fn releaseHeld(pt: Zcu.PerThread) void {
    const zcu = pt.zcu;
    const t = thread(zcu, pt.tid);
    if (t.held.items.len == 0 or InternPool.wip_depth > 0) return;
    const s = &zcu.sema;
    lockClaims(zcu);
    defer unlockClaims(zcu);
    for (t.held.items) |unit| {
        const entry = s.claims.get(unit) orelse continue;
        if (entry.state != .held or entry.owner != pt.tid) continue;
        assert(s.claims.remove(unit));
        s.ready_added +|= 1;
        wakeSleepers(zcu, unit);
    }
    t.held.clearRetainingCapacity();
}

// ---------------------------------------------------------------------------------------------
// Picking ready units (#3, #7)

/// Picks a ready unit by the configured order, skipping units another thread owns.
/// Caller holds the graph lock if workers run.
pub fn pickReady(zcu: *Zcu) ?AnalUnit {
    const s = &zcu.sema;
    const funcs = zcu.outdated_ready.funcs.keys();
    const other = zcu.outdated_ready.other.keys();
    const total = funcs.len + other.len;
    if (total == 0) return null;

    const start: usize = switch (s.config.order) {
        // Functions first, as upstream: they feed codegen sooner.
        .default => 0,
        .reverse => total - 1,
        .shuffle => s.rng.random().uintLessThan(usize, total),
    };
    var i: usize = 0;
    while (i < total) : (i += 1) {
        const at = switch (s.config.order) {
            .reverse => total - 1 - i,
            else => (start + i) % total,
        };
        const unit: AnalUnit = if (at < funcs.len) .wrap(.{ .func = funcs[at] }) else other[at - funcs.len];
        if (s.active and s.claims.contains(unit)) continue;
        return unit;
    }
    return null;
}

// ---------------------------------------------------------------------------------------------
// Workers (#7)

const UnitRunner = *const fn (pt: Zcu.PerThread, unit: AnalUnit) (Allocator.Error || Io.Cancelable)!void;

/// Runs the parallel phase: `worker_count` workers, the calling thread being one of them.
/// Returns when no unit is ready and none is running.
pub fn runWorkers(pt: Zcu.PerThread, worker_count: u32, run: UnitRunner) (Allocator.Error || Io.Cancelable)!void {
    const zcu = pt.zcu;
    const s = &zcu.sema;
    const io = zcu.comp.io;
    assert(worker_count > 1);
    assert(!s.active);
    assert(s.claims.count() == 0);
    assert(s.deferred.items.len == 0);

    // Done bits describe this run of the workers only: the serial tail and later updates
    // reset units, so the bits are dropped when the workers stop.
    try s.done_bits.init(zcu.gpa);
    defer s.done_bits.deinit(zcu.gpa);

    s.active = true;
    s.done = false;
    s.in_flight = 0;
    zcu.intern_pool.parallel_active = true;
    defer { // runs after the workers have stopped
        s.active = false;
        zcu.intern_pool.parallel_active = false;
        // The serial code after this point only knows deferred claims (`beginUnit`). For every other
        // unit the outdated sets and the recorded failures say what to do, as with one thread.
        s.claims.clearRetainingCapacity();
        for (s.deferred.items) |unit| {
            // Each deferred unit had an entry, so there is capacity.
            s.claims.putAssumeCapacity(unit, .{ .state = .deferred, .owner = pt.tid });
        }
    }

    var group: Io.Group = .init;
    defer group.cancel(io);
    var started: u32 = 1;
    while (started < worker_count) : (started += 1) {
        group.concurrent(io, workerMain, .{ zcu, run }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => break, // fewer workers; correctness does not depend on the count
        };
    }
    log.debug("parallel analysis: {d} workers", .{started});
    workerLoop(pt, run);
    try group.await(io);
}

fn workerMain(zcu: *Zcu, run: UnitRunner) void {
    const io = zcu.comp.io;
    const tid: Zcu.PerThread.Id = .acquire(io);
    defer tid.release(io);
    const active = zcu.activate(tid);
    defer active.deactivate();
    workerLoop(active.pt, run);
}

fn workerLoop(pt: Zcu.PerThread, run: UnitRunner) void {
    current_tid = pt.tid;
    const zcu = pt.zcu;
    const t = thread(zcu, pt.tid);

    var finished: ?AnalUnit = null;
    while (true) { // ends when `s.done` is set: no unit ready and none in flight
        // One critical section ends the previous unit and picks the next.
        const unit = nextUnit(pt, finished) orelse return;
        run(pt, unit) catch |err| switch (err) {
            error.OutOfMemory => zcu.comp.setAllocFailure(),
            error.Canceled => {},
        };
        assert(t.in_progress.count() == 0);
        t.pending.assertEmpty();
        t.deferring = false;
        releaseHeld(pt);
        finished = unit;
    }
}

/// Marks `finished` done and picks a ready unit, sleeping while there is none. Returns `null` when
/// the run is over.
fn nextUnit(pt: Zcu.PerThread, finished: ?AnalUnit) ?AnalUnit {
    const zcu = pt.zcu;
    const s = &zcu.sema;
    const io = zcu.comp.io;
    const t = thread(zcu, pt.tid);

    lockClaims(zcu);
    defer unlockClaims(zcu);
    if (finished) |unit| {
        // A picked unit that turned out not to need analysis was never claimed as running.
        if (s.claims.getPtr(unit)) |entry| if (entry.state == .picked) {
            entry.state = .done_ok;
            wakeSleepers(zcu, unit);
        };
        assert(s.in_flight > 0);
        s.in_flight -= 1;
    }
    var idle_start: ?Io.Timestamp = null;
    defer if (idle_start) |start| {
        t.stats.idle_ns += nsSince(io, start);
    };
    while (!s.done) {
        if (pickReady(zcu)) |unit| {
            if (s.claims.put(zcu.gpa, unit, .{ .state = .picked, .owner = pt.tid })) |_| {
                s.in_flight += 1;
                return unit;
            } else |err| switch (err) {
                error.OutOfMemory => zcu.comp.setAllocFailure(),
            }
            break;
        }
        if (s.in_flight == 0) break;
        if (idle_start == null) idle_start = .now(io, .awake);
        s.ready_cond.waitUncancelable(io, &s.claim_mutex);
    }
    s.done = true;
    s.ready_added = std.math.maxInt(u32);
    return null;
}

// ---------------------------------------------------------------------------------------------
// Namespace re-scans on incremental updates (#10)

/// Marker stored in `Namespace.generation` while one thread re-scans the namespace.
pub const generation_scanning = std.math.maxInt(u32);

pub const ScanStart = union(enum) {
    up_to_date,
    /// The generation this scan replaces, to pass to `endScan` if it fails.
    mine: u32,
};

/// Decides who re-scans an outdated namespace. Returns `.mine` to exactly one caller, which must
/// call `endScan`. Other callers wait until that scan ends, then see `.up_to_date`.
pub fn beginScan(zcu: *Zcu, generation: *u32) ScanStart {
    const s = &zcu.sema;
    const io = zcu.comp.io;
    while (true) { // ends: a scan always ends (it never waits for a unit), or this thread takes it
        const g = @atomicLoad(u32, generation, .acquire);
        if (g == zcu.generation) return .up_to_date;
        if (g != generation_scanning) {
            if (@cmpxchgStrong(u32, generation, g, generation_scanning, .acq_rel, .acquire) == null) return .{ .mine = g };
            continue;
        }
        s.scan_mutex.lockUncancelable(io);
        defer s.scan_mutex.unlock(io);
        while (@atomicLoad(u32, generation, .acquire) == generation_scanning) {
            s.scan_cond.waitUncancelable(io, &s.scan_mutex);
        }
    }
}

/// Ends a scan started by `beginScan`. `new` is the current generation, or after a failed scan the
/// one `beginScan` returned, so that the next caller retries the scan and reports the same error.
pub fn endScan(zcu: *Zcu, generation: *u32, new: u32) void {
    const s = &zcu.sema;
    const io = zcu.comp.io;
    s.scan_mutex.lockUncancelable(io);
    defer s.scan_mutex.unlock(io);
    @atomicStore(u32, generation, new, .release);
    s.scan_cond.broadcast(io);
}

// ---------------------------------------------------------------------------------------------
// Serial tail (#4)

/// Puts deferred units back into the outdated set, in source order, for a single-threaded retry.
/// Returns whether there is anything to retry.
pub fn requeueDeferred(zcu: *Zcu) Allocator.Error!bool {
    const s = &zcu.sema;
    assert(!s.active);
    s.claims.clearRetainingCapacity();
    defer for (s.threads) |*t| t.quota_edges.clearRetainingCapacity();
    if (s.deferred.items.len == 0) return false;
    const gpa = zcu.gpa;
    raiseQuotasAlongEdges(zcu);

    sortBySourcePosition(zcu, s.deferred.items);
    log.debug("serial tail: retrying {d} units", .{s.deferred.items.len});
    for (s.deferred.items) |unit| {
        zcu.resetUnit(unit);
        if (zcu.global_assembly.fetchSwapRemove(unit)) |kv| gpa.free(kv.value);
        if (zcu.outdated.contains(unit)) continue;
        try zcu.outdated.put(gpa, unit, 0);
        switch (unit.unwrap()) {
            .func => |func| try zcu.outdated_ready.funcs.put(gpa, func, {}),
            else => try zcu.outdated_ready.other.put(gpa, unit, {}),
        }
    }
    s.deferred.clearRetainingCapacity();
    s.in_serial_tail = true;
    return true;
}

/// Records that generic instance `caller` called generic instance `callee` (#5, part 3).
pub fn noteQuotaEdge(pt: Zcu.PerThread, caller: InternPool.Index, callee: InternPool.Index) Allocator.Error!void {
    assert(pt.zcu.sema.order_independent);
    try thread(pt.zcu, pt.tid).quota_edges.append(pt.zcu.gpa, .{ .caller = caller, .callee = callee });
}

/// Raises each callee's stored branch quota to its caller's, until nothing changes. A generic
/// instance whose body ran before its highest-quota caller was analyzed then sees that quota
/// when the serial tail re-runs it, whatever the analysis order was.
fn raiseQuotasAlongEdges(zcu: *Zcu) void {
    const ip = &zcu.intern_pool;
    const io = zcu.comp.io;
    var changed = true;
    while (changed) { // ends: quotas only rise, and only to values some caller already holds
        changed = false;
        for (zcu.sema.threads) |*t| for (t.quota_edges.items) |e| {
            const q = zcu.funcInfo(e.caller).branchQuotaUnordered(ip);
            const callee = zcu.funcInfo(e.callee);
            if (q > callee.branchQuotaUnordered(ip)) {
                callee.maxBranchQuota(ip, io, q);
                changed = true;
            }
        };
    }
}

/// True when a branch-quota failure in the current unit must be retried in the serial tail
/// instead of reported (#5, part 3): the unit is a generic instance, whose quota depends on which
/// callers were analyzed before its body ran.
pub fn shouldDeferQuotaFailure(zcu: *Zcu, owner: AnalUnit) bool {
    const s = &zcu.sema;
    if (!s.order_independent or s.in_serial_tail) return false;
    const func = switch (owner.unwrap()) {
        .func => |f| f,
        else => return false,
    };
    return zcu.funcInfo(func).generic_owner != .none;
}

/// Sorts units by a key that does not depend on analysis order (#5, part 2): the file the unit
/// is declared in (root, then sub path), the ZIR instruction that declares it, the unit kind, and
/// finally the fully qualified name. The same key orders tests, global assembly, exports and
/// errors, so output order does not depend on which thread ran first.
pub fn sortBySourcePosition(zcu: *Zcu, units: []AnalUnit) void {
    std.mem.sort(AnalUnit, units, zcu, struct {
        fn lessThan(z: *Zcu, a: AnalUnit, b: AnalUnit) bool {
            return orderUnits(z, a, b) == .lt;
        }
    }.lessThan);
}

/// Total order over units used by `sortBySourcePosition`. Never reads an InternPool index value.
pub fn orderUnits(zcu: *Zcu, a: AnalUnit, b: AnalUnit) std.math.Order {
    const ka = sortKey(zcu, a);
    const kb = sortKey(zcu, b);
    return orderKeys(ka, kb);
}

/// Orders two units which report something from the same source position, usually instances of one
/// generic function: by where each was first referenced, which is the order in which one thread would
/// normally reach them, then by `orderUnits`. `refs` comes from `Zcu.resolveReferences`.
pub fn orderReportingUnits(
    zcu: *Zcu,
    refs: *const std.array_hash_map.Auto(AnalUnit, ?Zcu.ResolvedReference),
    a: AnalUnit,
    b: AnalUnit,
) std.math.Order {
    assert(zcu.sema.order_independent);
    // Instances can be nested: the references then come from the same position in two instances of an
    // outer function. Walk up until the positions differ.
    var unit_a = a;
    var unit_b = b;
    while (unit_a != unit_b) { // ends: a reference chain leads to an analysis root
        const ref_a = (refs.get(unit_a) orelse break) orelse break;
        const ref_b = (refs.get(unit_b) orelse break) orelse break;
        if (ref_a.src.order(ref_b.src, zcu).differ()) |o| return o;
        unit_a = ref_a.referencer;
        unit_b = ref_b.referencer;
    }
    return orderUnits(zcu, a, b);
}

pub const SortKey = struct {
    /// `Compilation.Path.Root` as an integer, or `maxInt` when the unit has no source location.
    root: u32,
    sub_path: []const u8,
    /// ZIR instruction index; instructions are emitted in source order within a file.
    inst: u32,
    kind: AnalUnit.Kind,
    name: []const u8,
};

pub fn orderKeys(ka: SortKey, kb: SortKey) std.math.Order {
    return std.math.order(ka.root, kb.root).differ() orelse
        std.mem.order(u8, ka.sub_path, kb.sub_path).differ() orelse
        std.math.order(ka.inst, kb.inst).differ() orelse
        std.math.order(@backingInt(ka.kind), @backingInt(kb.kind)).differ() orelse
        std.mem.order(u8, ka.name, kb.name);
}

/// Key of a tracked ZIR instruction plus a tie-break name. Used for things that are not units,
/// such as exports and test functions.
pub fn instKey(zcu: *Zcu, tracked: ?InternPool.TrackedInst.Index, kind: AnalUnit.Kind, name: []const u8) SortKey {
    const ip = &zcu.intern_pool;
    const full = if (tracked) |t| t.resolveFull(ip) else null;
    const f = full orelse return .{ .root = std.math.maxInt(u32), .sub_path = "", .inst = 0, .kind = kind, .name = name };
    const path = zcu.fileByIndex(f.file).path;
    return .{
        .root = @backingInt(path.root),
        .sub_path = path.sub_path,
        .inst = @backingInt(f.inst),
        .kind = kind,
        .name = name,
    };
}

pub fn sortKey(zcu: *Zcu, unit: AnalUnit) SortKey {
    const ip = &zcu.intern_pool;
    return switch (unit.unwrap()) {
        .nav_val, .nav_ty => |nav| navKey(zcu, nav, unit.kind),
        .func => |func| navKey(zcu, zcu.funcInfo(func).owner_nav, unit.kind),
        .type_layout, .struct_defaults => |ty| instKey(
            zcu,
            Type.fromInterned(ty).typeDeclInst(zcu),
            unit.kind,
            Type.fromInterned(ty).containerTypeName(ip).fqn.toSlice(ip),
        ),
        .@"comptime" => |cu| instKey(zcu, ip.getComptimeUnit(cu).zir_index, unit.kind, ""),
        .memoized_state => |stage| .{ .root = 0, .sub_path = "", .inst = 0, .kind = unit.kind, .name = @tagName(stage) },
    };
}

pub fn navKey(zcu: *Zcu, nav_index: InternPool.Nav.Index, kind: AnalUnit.Kind) SortKey {
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    return instKey(zcu, nav.srcInst(ip), kind, nav.fqn.toSlice(ip));
}

/// Puts outputs that analysis filled in thread order into source order (#5, part 2):
/// the test list and global assembly. Called once, after the serial tail.
pub fn sortOutputs(zcu: *Zcu) Allocator.Error!void {
    assert(zcu.sema.order_independent);
    assert(!zcu.sema.active);
    const TestOrder = struct {
        zcu: *Zcu,
        keys: []const InternPool.Nav.Index,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return orderKeys(navKey(ctx.zcu, ctx.keys[a], .nav_val), navKey(ctx.zcu, ctx.keys[b], .nav_val)) == .lt;
        }
    };
    zcu.test_functions.sort(TestOrder{ .zcu = zcu, .keys = zcu.test_functions.keys() });
    const AsmOrder = struct {
        zcu: *Zcu,
        keys: []const AnalUnit,
        pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
            return orderUnits(ctx.zcu, ctx.keys[a], ctx.keys[b]) == .lt;
        }
    };
    zcu.global_assembly.sort(AsmOrder{ .zcu = zcu, .keys = zcu.global_assembly.keys() });
}

/// Debugging aid for #4: returns true when this unit should be deferred on purpose.
pub fn shouldForceDefer(pt: Zcu.PerThread) bool {
    const s = &pt.zcu.sema;
    if (s.config.defer_every == 0 or s.in_serial_tail) return false;
    const t = thread(pt.zcu, pt.tid);
    t.defer_counter += 1;
    return t.defer_counter % s.config.defer_every == 0;
}

/// Sums every thread's counters into one table and prints it.
pub fn printStats(zcu: *Zcu) void {
    var total: SemaStats = .{};
    for (zcu.sema.threads) |*t| total.add(&t.stats);
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    total.print(&w) catch {};
    std.debug.print("{s}", .{w.buffered()});
}

test "Pending.firstOf finds the entries of the nested unit only" {
    const outer: AnalUnit = .wrap(.{ .memoized_state = .main });
    const nested: AnalUnit = .wrap(.{ .memoized_state = .panic });
    const ref: Pending.TypeRef = .{ .unit = outer, .referenced = .none, .src = undefined };
    var refs: [3]Pending.TypeRef = @splat(ref);
    refs[2].unit = nested;
    try std.testing.expectEqual(2, Pending.firstOf(Pending.TypeRef, &refs, nested));
    try std.testing.expectEqual(0, Pending.firstOf(Pending.TypeRef, refs[0..2], outer));
    try std.testing.expectEqual(2, Pending.firstOf(Pending.TypeRef, refs[0..2], nested));
    try std.testing.expectEqual(0, Pending.firstOf(Pending.TypeRef, refs[0..0], outer));
}
