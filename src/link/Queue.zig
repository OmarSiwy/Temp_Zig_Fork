//! Stores and manages the queue of link tasks. Each task is either a `PrelinkTask` or a `ZcuTask`.
//!
//! There are two `std.Io.Queue`s, for prelink and ZCU tasks respectively. The compiler writes tasks
//! to these queues, and a single concurrent linker task receives and processes them. `Compilation`
//! is responsible for calling `finishPrelinkQueue` and `finishZcuQueue` once all relevant tasks
//! have been queued. All prelink tasks must be queued and completed before any ZCU tasks can be
//! processed.
//!
//! If concurrency is unavailable, the `enqueuePrelink` and `enqueueZcu` functions will instead run
//! the given tasks immediately---the queues are unused.
//!
//! If the codegen backend does not permit concurrency, then `Compilation` will call `finishZcuQueue`
//! early so that the concurrent linker task exists after prelink and ZCU tasks will run
//! non-concurrently in `enqueueZcu`.

/// This is the concurrent call to `runLinkTasks`. It may be set to non-`null` in `start`, and is
/// set to `null` by the main thread after it is canceled. It is not otherwise modified; as such, it
/// may be checked non-atomically. If a task is being queued and this is `null`, tasks must be run
/// eagerly.
future: ?std.Io.Future(Io.Cancelable!void),

/// This is only used if `future == null` during prelink. In that case, it is used to ensure that
/// only one prelink task is run at a time.
prelink_mutex: std.Io.Mutex,

/// Inputs that became ready during the update and wait for the rest (see `holdsInputs`). With a
/// link thread only that thread uses the list; otherwise `prelink_mutex` guards it. Empty between
/// updates.
held_prelink: std.ArrayList(PrelinkTask),

/// Only valid if `future != null`.
prelink_queue: std.Io.Queue(PrelinkTask),
/// Only valid if `future != null`.
zcu_queue: std.Io.Queue(ZcuTask),

/// The capacity of the task queue buffers.
pub const buffer_size = 512;

/// The initial `Queue` state, containing no tasks, expecting no prelink tasks, and with no running worker thread.
/// The `queued_prelink` field may be appended to before calling `start`.
pub const empty: Queue = .{
    .future = null,
    .prelink_mutex = .init,
    .held_prelink = .empty,
    .prelink_queue = undefined, // set in `start` if needed
    .zcu_queue = undefined, // set in `start` if needed
};

pub fn cancel(q: *Queue, io: Io) void {
    if (q.future) |*f| {
        defer q.future = null;
        f.cancel(io) catch {};
    }
}

pub fn wait(q: *Queue, io: Io) Io.Cancelable!void {
    if (q.future) |*f| {
        defer q.future = null;
        try f.await(io);
    }
}

/// This is expected to be called exactly once, after which the caller must not directly access
/// `queued_prelink` any longer. This will spawn the link thread if necessary.
pub fn start(
    q: *Queue,
    comp: *Compilation,
    arena: Allocator,
) Allocator.Error!void {
    assert(q.future == null);
    q.prelink_queue = .init(try arena.alloc(PrelinkTask, buffer_size));
    q.zcu_queue = .init(try arena.alloc(ZcuTask, buffer_size));
    if (comp.io.concurrent(runLinkTasks, .{ q, comp })) |future| {
        // We will run link tasks concurrently.
        q.future = future;
    } else |err| switch (err) {
        error.ConcurrencyUnavailable => {
            // We will run link tasks on the main thread.
            q.prelink_queue = undefined;
            q.zcu_queue = undefined;
        },
    }
}

/// Enqueues all prelink tasks in `tasks`. Asserts that they were expected, i.e. that
/// the queue is not yet closed. Also asserts that `tasks.len` is not 0.
pub fn enqueuePrelink(q: *Queue, comp: *Compilation, tasks: []const PrelinkTask) Io.Cancelable!void {
    const io = comp.io;

    if (q.future != null) {
        q.prelink_queue.putAll(io, tasks) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => unreachable,
        };
    } else {
        try q.prelink_mutex.lock(io);
        defer q.prelink_mutex.unlock(io);
        const hold = holdsInputs(comp);
        for (tasks) |task| q.doOrHoldPrelinkTask(comp, task, hold);
    }
}

/// Whether the inputs that become ready during the update (objects compiled from C sources, runtime
/// libraries) are held back until all of them are known, and then loaded in an order that does not
/// depend on which was finished first (fork issue #12). Otherwise every self-hosted linker sees them
/// in completion order. The inputs of the command line are in command-line order either way.
///
/// The price: these inputs are parsed after the last of them is ready, not while others compile.
fn holdsInputs(comp: *const Compilation) bool {
    const zcu = comp.zcu orelse return false;
    return zcu.sema.reproducible();
}

fn doOrHoldPrelinkTask(q: *Queue, comp: *Compilation, task: PrelinkTask, hold: bool) void {
    switch (task) {
        .load_object, .load_archive, .load_dso => if (hold) {
            if (q.held_prelink.append(comp.gpa, task)) |_| return else |err| switch (err) {
                // Loading it now is still a correct link, of a build that has failed anyway.
                error.OutOfMemory => comp.link_diags.setAllocFailure(),
            }
        },
        .load_explicitly_provided,
        .load_host_libc,
        .load_tbd,
        .load_darwin_sdk_settings,
        => {},
    }
    link.doPrelinkTask(comp, task);
}

const HeldInputKey = struct {
    /// Objects, then archives, then shared objects, like a link line.
    kind: u8,
    basename: []const u8,
    /// For an object compiled here, the digest of its compilation. Tells `a/util.c` from `b/util.c`.
    parent_basename: []const u8,

    fn of(task: PrelinkTask) HeldInputKey {
        const path = switch (task) {
            .load_object, .load_dso => |path| path,
            .load_archive => |archive| archive.path,
            .load_explicitly_provided,
            .load_host_libc,
            .load_tbd,
            .load_darwin_sdk_settings,
            => unreachable, // `doOrHoldPrelinkTask` does not hold these
        };
        return .{
            .kind = switch (task) {
                .load_object => 0,
                .load_archive => 1,
                .load_dso => 2,
                else => unreachable,
            },
            .basename = std.fs.path.basename(path.sub_path),
            .parent_basename = std.fs.path.basename(std.fs.path.dirname(path.sub_path) orelse ""),
        };
    }

    /// Not the full path, which changes with the cwd and the cache directory. Inputs that are equal
    /// here keep the order in which they arrived.
    fn lessThan(_: void, lhs_task: PrelinkTask, rhs_task: PrelinkTask) bool {
        const lhs: HeldInputKey = .of(lhs_task);
        const rhs: HeldInputKey = .of(rhs_task);
        if (lhs.kind != rhs.kind) return lhs.kind < rhs.kind;
        return switch (std.mem.order(u8, lhs.basename, rhs.basename)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.lessThan(u8, lhs.parent_basename, rhs.parent_basename),
        };
    }
};

/// Loads the inputs that `doOrHoldPrelinkTask` held, in a fixed order. Called once no more can come.
fn runHeldPrelinkTasks(q: *Queue, comp: *Compilation) void {
    defer q.held_prelink.clearAndFree(comp.gpa);
    std.mem.sort(PrelinkTask, q.held_prelink.items, {}, HeldInputKey.lessThan);
    for (q.held_prelink.items) |task| link.doPrelinkTask(comp, task);
}

pub fn enqueueZcu(
    q: *Queue,
    comp: *Compilation,
    tid: Zcu.PerThread.Id,
    task: ZcuTask,
) Io.Cancelable!void {
    const io = comp.io;

    if (q.future != null) {
        if (q.zcu_queue.putOne(io, task)) |_| {
            return;
        } else |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => {
                // This path is hit if the backend does not support `Zcu.Feature.separate_thread`.
                // In that case, the linker processes *prelink* tasks on a thread, but once prelink
                // completes we want to move processing to the main thread for all ZCU tasks. To
                // achieve this, `Compilation.update` immmediately closes the ZCU task queue at the
                // start of the update, causing `runLinkTasks` to exit as soon as prelink completes.
                // So here we just need to wait for that, then fall back to the single-threaded path.
                try q.wait(io);
            },
        }
    }

    link.doZcuTask(comp, tid, task);
}

pub fn finishPrelinkQueue(q: *Queue, comp: *Compilation) Io.Cancelable!void {
    if (q.future != null) {
        q.prelink_queue.close(comp.io);
        return;
    }
    {
        try q.prelink_mutex.lock(comp.io);
        defer q.prelink_mutex.unlock(comp.io);
        q.runHeldPrelinkTasks(comp);
    }
    // If linking non-concurrently, we must run prelink.
    prelink: {
        const lf = comp.bin_file orelse break :prelink;
        if (lf.post_prelink) break :prelink;
        if (comp.zcu != null and comp.zcu.?.llvm_parts.len != 0) {
            // Don't call `prelink` just yet. It will be the frontend's responsibility instead,
            // after it sends the ZCU object emitted by LLVM as the final link input.
            break :prelink;
        }

        lf.prelink() catch |err| switch (err) {
            error.OutOfMemory => comp.link_diags.setAllocFailure(),
            error.AlreadyReported => {},
            error.Canceled => |e| return e,
        };
    }
}

pub fn finishZcuQueue(q: *Queue, comp: *Compilation) void {
    if (q.future != null) {
        q.zcu_queue.close(comp.io);
    }
}

fn runLinkTasks(q: *Queue, comp: *Compilation) Io.Cancelable!void {
    const io = comp.io;
    const tid: Zcu.PerThread.Id = .acquire(io);
    defer tid.release(io);

    var have_idle_tasks = true;

    const hold = holdsInputs(comp);
    defer q.held_prelink.clearAndFree(comp.gpa); // if canceled before they ran

    prelink_tasks: while (true) {
        var task_buf: [128]PrelinkTask = undefined;
        const limit: usize = if (have_idle_tasks) 0 else 1;
        const n = q.prelink_queue.get(io, &task_buf, limit) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => break :prelink_tasks,
        };
        if (n == 0) {
            assert(have_idle_tasks);
            have_idle_tasks = link.doIdleTask(comp) catch |err| switch (err) {
                error.Canceled => |e| return e,
                error.AlreadyReported => false,
                error.OutOfMemory => more_idle_tasks: {
                    comp.link_diags.setAllocFailure();
                    break :more_idle_tasks false;
                },
            };
        } else for (task_buf[0..n]) |task| {
            q.doOrHoldPrelinkTask(comp, task, hold);
            have_idle_tasks = true;
        }
    }
    q.runHeldPrelinkTasks(comp);

    // We've finished the prelink tasks, so run prelink if necessary.
    prelink: {
        const lf = comp.bin_file orelse break :prelink;
        if (lf.post_prelink) break :prelink;
        if (comp.zcu != null and comp.zcu.?.llvm_parts.len != 0) {
            // Don't call `prelink` just yet. It will be the frontend's responsibility instead,
            // after it sends the ZCU object emitted by LLVM as the final link input.
            break :prelink;
        }
        lf.prelink() catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.OutOfMemory => comp.link_diags.setAllocFailure(),
            error.AlreadyReported => {},
        };
    }

    have_idle_tasks = true;
    zcu_tasks: while (true) {
        var task_buf: [128]ZcuTask = undefined;
        const limit: usize = if (have_idle_tasks) 0 else 1;
        const n = q.zcu_queue.get(io, &task_buf, limit) catch |err| switch (err) {
            error.Canceled => |e| return e,
            error.Closed => break :zcu_tasks,
        };
        if (n == 0) {
            assert(have_idle_tasks);
            have_idle_tasks = link.doIdleTask(comp) catch |err| switch (err) {
                error.Canceled => |e| return e,
                error.AlreadyReported => false,
                error.OutOfMemory => more_idle_tasks: {
                    comp.link_diags.setAllocFailure();
                    break :more_idle_tasks false;
                },
            };
        } else for (task_buf[0..n]) |task| {
            link.doZcuTask(comp, tid, task);
            have_idle_tasks = true;
        }
    }
}

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Compilation = @import("../Compilation.zig");
const InternPool = @import("../InternPool.zig");
const link = @import("../link.zig");
const PrelinkTask = link.PrelinkTask;
const Queue = @This();
const Zcu = @import("../Zcu.zig");
const ZcuTask = link.ZcuTask;
