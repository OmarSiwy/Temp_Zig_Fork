# 3. Several threads analyzing at once

## The idea in plain words

Picture a kitchen with one list of dishes to cook. Several cooks take dishes off the list. Some
dishes need another dish first (a sauce). Three rules keep the cooks out of trouble:

1. **Claim before cooking.** A cook writes their name next to a dish before starting it, so two
   cooks never cook the same dish.
2. **Wait for the owner.** If your dish needs a sauce that someone else has claimed, wait until they
   finish it.
3. **Don't wait in a circle.** If you would wait for Bob, who waits for Carol, who waits for you,
   nobody ever finishes. Instead, give up on your dish for now and put it on a "do at the end, alone"
   list.

That is exactly the fork's design, with "dish" = AnalUnit, "cook" = analysis thread, "claim" = an
entry in a claim table, and the "end alone" list = the **serial tail**.

## Walkthrough: two threads need `limit`

The running example with `--sema-threads=2`. T1 is the main thread, T2 a pool thread. The steps
below name the real functions; the rest of the chapter shows their code.

![T1 claims nav_val limit while T2 waits for it; T1's endUnit wakes T2, which continues](img/03-claim-and-wait.svg)

| Step | T1 | T2 | Claim table (relevant entries) |
|---|---|---|---|
| 1 | `nextUnit` picks `func first` from the ready set | `nextUnit` picks `func second` | `func first`: picked by T1; `func second`: picked by T2 |
| 2 | In `first`'s body, meets `limit`. `beginUnit(nav_val limit)` finds no entry; `decide` records the claim. Stack: `func first`, `nav_val limit`. | | `nav_val limit`: running, owner T1 |
| 3 | Analyzes `limit`: claims and analyzes `nav_val computeLimit`, runs the comptime call, gets 10. `claimImplicit` also takes `nav_ty limit`, because the value settles the type. | `second` calls `first()`: `nav_val first` already has its done bit, so `beginUnit` returns at once, with no lock. Then meets `limit`. `beginUnit` sees "running, owner T1" and calls `waitFor`. | unchanged |
| 4 | | `waitFor`: T1 is not waiting on anything, so there is no cycle. Records `T2.waiting_on = nav_val limit` and sleeps. | unchanged |
| 5 | `endUnit(nav_val limit)`: applies the buffered references, sets the claim to `done_ok`, wakes T2 (it is sleeping on exactly this unit), and sets the done bit last. | | `nav_val limit`: done_ok |
| 6 | Continues `first` with `limit = 10`. | Wakes, clears `waiting_on`, reads the claim again: `done_ok`. `beginUnit` returns `settled_ok`, and `second` continues with the value T1 stored in the Nav. | |
| 7 | | A third request for `limit` from anyone hits the done bit and takes no lock. | |

Two things did not happen. No thread analyzed `limit` twice: the claim made T2 wait instead. And no
idle worker picked `nav_val limit` from the ready set while T1 was on it: `pickReady` skips every unit
that has a claim.

The plan for this is in GitHub issues #4 (per-thread state and deferral) and #7 (workers). It was
chosen ("Option A, claim or wait, per unit") because Sema needs no restructuring: every place where
one unit needs another already goes through one of the seven `ensure*UpToDate` functions. Only those
seven entry points change.

## Step 1: state that used to be global becomes per thread

Upstream had one `analysis_in_progress` stack, one current progress node and one current timer in
`Zcu`. Upstream's own comment said "when we thread semantic analysis, we will want one of these per
thread". The fork moves them into `SemaParallel.Thread`, one per thread id:

```zig
// src/Zcu/SemaParallel.zig:121-149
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
    sleeping_on: ?AnalUnit = null,
    wake: Io.Condition = .init,
    defer_counter: u32 = 0,
    held: std.ArrayList(AnalUnit) = .empty,
    quota_edges: std.ArrayList(QuotaEdge) = .empty,
    identities: Zcu.Identity.Cache = .empty,
    pending: Pending = .{},
    stats: SemaStats = .{},
```

The global fields are removed from `Zcu` and replaced by one `sema: SemaParallel.State`:

```diff
// src/Zcu.zig:89-97
-/// Eventually, when we thread semantic analysis, we will want one of these per thread.
-cur_sema_prog_node: std.Progress.Node,
+sema: SemaParallel.State,
...
-analysis_in_progress: std.array_hash_map.Auto(AnalUnit, ?*const DependencyReason),
...
-cur_analysis_timer: ?Compilation.Timer,
```

Every push and pop of the old stack becomes `enterUnit`/`leaveUnit`, and every "is it in progress?"
check becomes `onMyStack`:

```diff
// src/Zcu/PerThread.zig, analyzeNavVal (and six similar places)
-    try zcu.analysis_in_progress.putNoClobber(gpa, anal_unit, reason);
-    defer assert(zcu.analysis_in_progress.swapRemove(anal_unit));
+    try Zcu.SemaParallel.enterUnit(pt, anal_unit, reason);
+    defer Zcu.SemaParallel.leaveUnit(pt, anal_unit);
```

**Why:** with one shared stack, thread 1's units and thread 2's units would be mixed. A dependency
loop check would find a unit "in progress" that is only in progress on another thread, and report a
loop that does not exist. The progress bar and timer would rename each other's nodes.

## Step 2: the claim table

`SemaParallel.State` (`src/Zcu/SemaParallel.zig:285-375`) holds a map from unit to `Claim`:

```zig
// src/Zcu/SemaParallel.zig:268-283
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
```

How a claim moves between these states while workers run:

![A claim goes from no claim to picked or running, then to done_ok, done_failed or deferred; held claims return to no claim when the type is finished](img/03-unit-states.svg)

Note: issue #7 planned 16 sharded claim maps. The code uses one `claim_mutex` guarding one map and
the ready sets. Commit `329f47f59a` then removed this lock from the hot paths instead (step 8).

## Step 3: entering a unit (`beginUnit`)

Each of the seven `ensure*UpToDate` functions now starts like this:

```diff
// src/Zcu/PerThread.zig:1755ff, ensureNavValUpToDate (the other six are alike)
-    assert(!zcu.analysis_in_progress.contains(anal_unit));
+    assert(!Zcu.SemaParallel.onMyStack(pt, anal_unit));
     try zcu.ensureNavValAnalysisQueued(nav_id);
+    var begin = try Zcu.SemaParallel.beginUnit(pt, anal_unit);
+    switch (begin.result) {
+        .settled_ok => return,
+        .settled_failed => return error.AnalysisFail,
+        .check => {},
+    }
     const was_outdated = zcu.clearOutdatedState(anal_unit);
+    try begin.decide(was_outdated);
+    var unit_failed = true;
+    defer begin.end(unit_failed);
```

`beginUnit` (`src/Zcu/SemaParallel.zig:617`) looks at the claim:

```zig
// src/Zcu/SemaParallel.zig:637-662
    releaseHeld(pt);
    lockClaims(zcu);
    while (true) { // ends: the unit has no owner, or is settled, or `waitFor` defers this thread
        const entry = s.claims.get(unit) orelse break;
        switch (entry.state) {
            .held, .picked => if (entry.owner == pt.tid) break,
            .running => assert(entry.owner != pt.tid), // callers check `onMyStack` first
            .done_ok => { unlockClaims(zcu); return .{ ... .result = .settled_ok ... }; },
            .done_failed => { unlockClaims(zcu); return .{ ... .result = .settled_failed ... }; },
            .deferred => { unlockClaims(zcu); return deferTop(pt); },
        }
        // Owned by another thread.
        unlockClaims(zcu);
        try waitFor(pt, unit);
        lockClaims(zcu);
    }
    return .{ .pt = pt, .unit = unit, .result = .check, .locked = true };
```

So there are four outcomes: nobody has it (take it), someone finished it (use the result),
someone is running it (wait, then look again), it was deferred (defer too: whoever depends on a
deferred unit cannot finish correctly now either).

When the result is `.check`, the claim lock is still held. The upstream code then runs
`clearOutdatedState` ("was it outdated?") under that lock, and `Begin.decide` records the claim as
`running`:

```zig
// src/Zcu/SemaParallel.zig:585-599
    pub fn decide(b: *Begin, was_outdated: bool) Allocator.Error!void {
        ...
        if (!b.locked) { b.claimed = was_outdated; return; }
        defer { b.locked = false; unlockGraph(zcu); }
        try zcu.sema.claims.put(zcu.gpa, b.unit, .{ .state = .running, .owner = b.pt.tid });
        thread(zcu, b.pt.tid).stats.claims += 1;
        b.claimed = true;
    }
```

**A bug that shaped this.** The first version only took the claim when the unit was outdated.
Commit `6dfa595b79` explains what went wrong: units that are reached lazily and never queued, such
as `memoized_state`, were analyzed with no claim. Their analysis writes values one at a time, and the
"already resolved?" check reads the first of them. A second thread saw the first value, returned
early, and read the next one while it was still empty:

```text
thread N panic: reached unreachable code
Type.fromInterned <- Sema.getStdLangType <- zirStdLangValue
```

It crashed 8 of 20 runs of a small file at `--sema-threads=4`; after the fix, 0 of 30. That is why
`decide` claims every unit it checks while workers run, whether or not it was outdated.

A related bug (`18aaed7841`): `ensureMemoizedStateUpToDate` returned early with `unit_failed` still
true, so its claim was recorded as failed and every unit needing it failed with "referenced transitive
analysis errors, but none actually emitted". That is why each early `return` now sets
`unit_failed = false` first, as in the diff above.

## Step 4: waiting, and finding cycles (`waitFor`)

```zig
// src/Zcu/SemaParallel.zig:675-724, trimmed
fn waitFor(pt: Zcu.PerThread, unit: AnalUnit) error{AnalysisFail}!void {
    // A thread building a type never blocks (rule W1, #6): it defers instead, so a thread
    // waiting for that type can always make progress.
    if (InternPool.wip_depth > 0) return deferTop(pt);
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
    ...
    while (ownerIfRunning(s, unit) != null) me.wake.waitUncancelable(io, &s.claim_mutex);
```

A worked example. T1 analyzes `A`'s layout, which needs `B`. T2 analyzes `B`'s layout, which needs
`A`.

- T1 calls `waitFor(B)`. Owner of B is T2. T2 is not waiting on anything yet. T1 records
  `waiting_on = B` and sleeps.
- T2 calls `waitFor(A)`. Owner of A is T1. T1 is waiting on B, whose owner is T2, which is T2
  itself. Cycle found: T2 defers.

Each choice in this function prevents a specific failure (all from issue #7):

- **The record and the walk happen under one lock (`wait_mutex`).** Otherwise T1 and T2 could both
  check before either recorded its wait, both see no cycle, and both sleep forever.
- **The owner is read again under the lock.** If T2 finished A a moment ago and now waits on
  something T1 holds, using the stale owner would report a cycle that does not exist.
- **A cycle of waits is always a real dependency loop.** Each wait is a real dependency of the
  thread's top unit, and each unit on a stack depends on the one above it. So valid programs never
  defer because of this.
- **A thread building a type never waits** (`wip_depth > 0`). Chapter 5 explains rule W1: other
  threads may be waiting for that type, so its builder must not block on them.

Waking is targeted. `endUnit` calls `wakeSleepers`, which signals only threads whose `sleeping_on`
is the finished unit (`src/Zcu/SemaParallel.zig:450-457`). An earlier version used one condition
variable for everyone; commit `329f47f59a` replaced it ("wake only who waits").

## Step 5: deferral and the serial tail

"Deferring" means: stop analyzing this unit, unwind as if it failed, but do not report an error.
Retry it at the end on one thread.

```zig
// src/Zcu/SemaParallel.zig:503-514
pub fn deferTop(pt: Zcu.PerThread) error{AnalysisFail} {
    markDeferring(pt);
    return error.AnalysisFail;
}
pub fn markDeferring(pt: Zcu.PerThread) void {
    assert(!pt.zcu.sema.in_serial_tail);
    const t = thread(pt.zcu, pt.tid);
    t.deferring = true;
}
```

The `deferring` flag stays set while the stack unwinds, so every unit below the top on this thread
is deferred too (they all depended on the top). `endUnit` turns the claim into `.deferred` and
appends the unit to `State.deferred` (`src/Zcu/SemaParallel.zig:769-772`).

Dependency loops found on a thread's own stack also defer while workers run, because where the
thread entered the loop depends on timing:

```diff
// src/Sema.zig:36140ff, failWithDependencyLoop
+    // While analysis threads run, where this thread entered the loop depends on timing, and so
+    // would the error. The units are retried on one thread instead, which reports it (issue #7).
+    if (zcu.sema.active) {
+        Zcu.SemaParallel.markDeferring(pt);
+        return sema.failTransitive(.dependency_loop);
+    }
```

Follow the A/B loop of step 4 to the end:

| Step | T1 | T2 |
|---|---|---|
| 1 | holds `type_layout A`, sleeps waiting for `type_layout B` | holds `type_layout B`, finds the cycle, calls `deferTop` |
| 2 | | the error unwinds T2's stack; `endUnit(B)` sees `deferring`, sets B's claim to `deferred`, appends B to the deferred list, and wakes T1 |
| 3 | wakes, reads B's claim again: `deferred`, so `beginUnit` calls `deferTop` too | stack empty; `deferring` is cleared; picks other work |
| 4 | `endUnit(A)`: A is deferred as well | |
| 5 | Workers run out of work and stop. The deferred list is A, B. | |
| 6 | Serial tail, one thread: A and B are sorted by source position (A first), reset, and queued again. Analyzing A needs B, B needs A, A is on this thread's own stack: upstream's `failWithDependencyLoop` reports "dependency loop" starting at A. | |

The error is the same on every run because the tail always starts from the first unit in source
order, not from whichever thread happened to find the cycle.

After the workers stop, the main loop runs again on one thread, now with the deferred units put back:

```zig
// src/Zcu/PerThread.zig:334-350
    const worker_count = pt.semaWorkerCount();
    if (worker_count > 1) try Zcu.SemaParallel.runWorkers(pt, worker_count, runUnit);

    const st = Zcu.SemaParallel.thread(zcu, pt.tid);
    while (true) { // ends after one serial tail: units are deferred at most once
        while (try zcu.findOutdatedToAnalyze()) |unit| {
            try runUnit(pt, unit);
            st.deferring = false;
        }
        if (!try Zcu.SemaParallel.requeueDeferred(zcu)) break;
    }
    zcu.sema.in_serial_tail = false;
    if (zcu.sema.order_independent) try Zcu.SemaParallel.sortOutputs(zcu);
```

`requeueDeferred` (`src/Zcu/SemaParallel.zig:1046`) sorts the deferred units by source position,
resets each one (deletes its errors, references, exports, global assembly), puts it back in the
outdated sets and sets `in_serial_tail`. In the tail, upstream's unchanged loop error code reports
any real loop.

**What a retry must undo or repeat** (from issue #4):

1. *Memoized comptime calls.* A memo hit returns the cached result and records no references. If a
   retried unit hit the memo of its own first run, everything reached only through that call would
   look unreferenced (missing export or link error). So the tail turns memoization off:

   ```diff
   // src/Sema.zig:7211, analyzeCall
   +        if (zcu.sema.in_serial_tail) break :m false;
   ```

2. *Link tasks.* A deferred unit must not send its function or declaration to the linker, since the
   retry will. So `analyzeNavVal`, `analyzeFuncBody` and `ensureTypeLayoutUpToDate` check
   `!isDeferring(pt)` before enqueueing link work (see the `PerThread.zig` diff around lines 1597 and
   2127).

3. *Global assembly.* `resetUnit` did not clear it, so `requeueDeferred` removes it, and frees the
   string (bug fix `0720ece4aa`: the first version dropped the map entry and leaked the string).

4. *Dependents* (incremental only). A deferred unit has settled nothing, so `failureInvalidates`
   makes its dependents run again too (`235b0f0f2d`).

`--debug-defer-every=K` defers every K-th unit on purpose, to test that a retry leaves nothing
behind (`shouldForceDefer`, `src/Zcu/SemaParallel.zig:1234`).

## Step 6: one declaration, two units (`claimImplicit`)

For `const c = make();` with no type annotation, analyzing the value also settles the type unit
(`nav_ty`). Upstream does that inside `analyzeNavVal`. With threads, another thread could hold the
type unit at that moment. So the value's thread takes the type's claim too, unless someone else
already owns it:

```diff
// src/Zcu/PerThread.zig:2078-2090
-    if (zcu.clearOutdatedState(.wrap(.{ .nav_ty = nav_id }))) {
+    // With analysis threads (#7), this thread takes the type unit's claim here, unless another
+    // thread already owns it; that thread will wait for this value and then finish the type.
+    const implicit_type_claim = try Zcu.SemaParallel.claimImplicit(pt, .wrap(.{ .nav_ty = nav_id }));
+    defer if (implicit_type_claim) Zcu.SemaParallel.endUnit(pt, .wrap(.{ .nav_ty = nav_id }), false);
+    if (implicit_type_claim) {
```

Without this, two threads could each believe they own the type unit. On incremental updates this
pairing also decides whether the type "changed" (chapter 9).

## Step 7: the workers

```zig
// src/Zcu/SemaParallel.zig:913-923
    var group: Io.Group = .init;
    defer group.cancel(io);
    var started: u32 = 1;
    while (started < worker_count) : (started += 1) {
        group.concurrent(io, workerMain, .{ zcu, run }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => break, // fewer workers; correctness does not depend on the count
        };
    }
    workerLoop(pt, run);
    try group.await(io);
```

The calling thread is one of the workers. Each worker gets a thread id, then loops on `nextUnit`,
which ends the previous unit and picks the next in one critical section
(`src/Zcu/SemaParallel.zig:958-996`). Picking uses `pickReady`, which skips any unit already in the
claim table. A worker with nothing to do sleeps on `ready_cond`. When no unit is ready and none is in
flight, `done` is set and everyone returns.

Workers start only when it is safe (`semaWorkerCount`, `src/Zcu/PerThread.zig:440`):

```zig
    if (requested <= 1) return 1;
    if (InternPool.single_threaded) return 1;
    if (build_options.io_mode != .threaded) return 1;
    // Deferral re-runs units with `resetUnit`, which needs incremental support compiled in.
    if (!dev.env.supports(.incremental)) return 1;
    if (comp.config.incremental and zcu.generation > 0 and
        zcu.outdated.count() < zcu.sema.config.parallel_update_min) return 1;
    // Link tasks must run on the linker's own thread ... LLVM allows that only with -fllvm-parts above 1.
    if (!zcu.backendSupportsFeature(.separate_thread)) return 1;
    if (comp.link_queue.future == null and comp.bin_file != null) return 1;
    // One thread id per thread: the linker keeps one for the whole update.
    if (comp.thread_limit < 3) return 1;
```

The LLVM condition matters: with one LLVM module, threads would all queue on its one lock, and the
link tasks would run on the analysis threads. Chapter 7 shows how `-fllvm-parts` lifts this.

## Step 8: keeping locks off the hot paths

Most calls to `beginUnit` find a unit that is already done. Taking a mutex for each would make
threads queue. Issue #11 added **done bits**: one bit per unit, set as the very last step of
`endUnit`, read with one atomic load and no lock:

```zig
// src/Zcu/SemaParallel.zig:630-635
    // Fast path (#11, change 1): a unit finished during this run answers without any lock.
    if (s.done_bits.isDone(unit)) {
        thread(zcu, pt.tid).stats.done_fast += 1;
        if (std.debug.runtime_safety) assertDoneInTable(zcu, unit);
        return .{ .pt = pt, .unit = unit, .result = .settled_ok, .locked = false };
    }
```

Debug builds check the claim table agrees ("the obvious twin"). Commit `16c258bcf7` reports 15.7
million lookups answered this way during self-analysis at 4 threads, with no mismatch.

Two more hot paths:

- **Queueing.** `ensureFuncBodyAnalysisQueued` first reads the "wanted" bit without a lock and
  returns if it is set (`src/Zcu.zig:3862ff`). The comment explains why that is safe: the thread that
  set the bit holds the graph lock until the unit is queued, and every "is it outdated?" check takes
  that lock.
- **Dependencies and references.** Each one used to take the side lock. Commit `76df500e77` buffers
  them per thread in `Pending` and applies a unit's entries under one lock hold in `endUnit`
  (`flushPending`, `src/Zcu/SemaParallel.zig:529`). Only the top unit of a stack adds entries, so its
  entries are always at the end of the lists (`Pending.firstOf`).

## Step 9: units queued while a type is being built (`held`)

Scanning a new struct's declarations queues its `comptime` blocks, tests and exports, before the type
is finished. Another worker could pick one up and see the half-built type through `@This()`. So while
a thread is building a type (`wip_depth > 0`), the units it queues are claimed as `.held` by that
thread, and released when it is done:

```zig
// src/Zcu/SemaParallel.zig:812-825
pub fn noteQueued(zcu: *Zcu, unit: AnalUnit) void {
    const s = &zcu.sema;
    if (!s.active) return;
    if (InternPool.wip_depth == 0) {
        s.ready_added +|= 1;
        return;
    }
    const tid = current_tid;
    s.claims.put(zcu.gpa, unit, .{ .state = .held, .owner = tid }) catch { ... };
    thread(zcu, tid).held.append(zcu.gpa, unit) catch zcu.comp.setAllocFailure();
}
```

## With one thread, nothing changes

Every lock helper starts with `if (!zcu.sema.active) return;`. `active` is true only inside
`runWorkers`. So `--sema-threads=1` runs upstream's code path, plus a few branches that are never
taken. This was the first rule of issue #1 ("Defaults are untouched"). Chapter 6 explains why the
default is no longer one thread.
