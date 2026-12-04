# 5. Shared data and its locks

## The idea

When two threads write the same table at the same time, the table can break. A hash map that grows
while another thread inserts can lose entries or crash. The fix is a **mutex** (a lock that one
thread holds at a time). But locks have two costs: threads queue on them (slow), and two threads that
each hold one lock and want the other's wait forever (a **deadlock**).

So the fork has a short list of locks, a fixed order in which they may be taken, and a rule that no
thread waits for analysis while holding one. The header of `src/Zcu/SemaParallel.zig` states it:

```zig
//! Lock order, outermost first:
//!   `wait_mutex` -> `claim_mutex` -> `side_mutex`
//! Every lock is a leaf with respect to analysis: no thread claims a unit, waits for a unit or
//! starts code generation while it holds one of them.
```

This chapter goes through the shared data in three groups: the fork's own locks in `Zcu`, the
InternPool, and a few single fixes. For each, the bug that showed it was needed, where there was one.

## Group 1: the fork's locks in `SemaParallel.State`

```zig
// src/Zcu/SemaParallel.zig:305-335, trimmed
    /// Guards `claims`, `deferred`, `in_flight`, `done`, `rng`, and `Zcu.outdated`,
    /// `Zcu.potentially_outdated` and `Zcu.outdated_ready` while `active`.
    claim_mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    ready_cond: Io.Condition = .init,
    ...
    /// Guards every `Thread.waiting_on`. Taken before `claim_mutex`.
    wait_mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    scan_mutex: Io.Mutex = .init,
    scan_cond: Io.Condition = .init,

    /// Guards the tables analysis writes on any thread: failed and transitive-failed units,
    /// compile logs, exports, dependencies, references, global assembly, test functions, the embed
    /// table and time-report counters. A leaf lock.
    side_mutex: Io.Mutex align(std.atomic.cache_line) = .init,
```

- **`claim_mutex`**, also called the graph lock (`lockGraph`). It guards the claim table and the
  work queue (`outdated`, `outdated_ready`). Queueing a unit and claiming it must be atomic with
  respect to each other; otherwise one thread can see a unit's "wanted" bit set before it is queued
  and conclude it is already analyzed (comment at `src/Zcu.zig:3862ff`).
- **`wait_mutex`**: who waits on what. Chapter 3 explains why the cycle walk and the record happen
  under it.
- **`side_mutex`**: the "side tables", written rarely by any thread.
- **`scan_mutex`**: namespace re-scans on incremental updates (chapter 9).

The `align(std.atomic.cache_line)` on each lock is commit `a2ae7f0182`: each lock gets a cache line
of its own, so taking one lock does not slow down threads touching a neighbouring field (false
sharing).

All helpers are no-ops with one thread:

```zig
// src/Zcu/SemaParallel.zig:400-411
pub fn lockSide(zcu: *Zcu) void {
    if (!zcu.sema.active) return;
    ...
    zcu.sema.side_mutex.lockUncancelable(io);
}
pub fn unlockSide(zcu: *Zcu) void {
    if (zcu.sema.active) zcu.sema.side_mutex.unlock(zcu.comp.io);
}
```

### What the side lock guards, and where

The fork adds `lockSide`/`unlockSide` pairs around each write to these tables. A sample:

```diff
// src/Sema.zig, failWithOwnedErrorMsg
-    try zcu.failed_analysis.putNoClobber(gpa, sema.owner, err_msg);
-    assert(!zcu.transitive_failed_analysis.contains(sema.owner));
+    {
+        Zcu.SemaParallel.lockSide(zcu);
+        defer Zcu.SemaParallel.unlockSide(zcu);
+        try zcu.failed_analysis.putNoClobber(gpa, sema.owner, err_msg);
+        assert(!zcu.transitive_failed_analysis.contains(sema.owner));
+    }
```

Other sites, all in the diff: `failTransitive`, `zirCompileLog`, `flushExports` (Sema.zig);
`addGlobalAssembly`, `addInlineReferenceFrame`, `resetUnit`, `addUnitReference`, `addTypeReference`
(Zcu.zig); `embedFile`, test function registration in `scanNamespace`, time-report counters,
`addDependency` (PerThread.zig); `addLinkLib` (Compilation.zig). Reads go through small helpers that
lock too, such as `unitFailed` and `isTestFunction` (`src/Zcu/SemaParallel.zig:461-471`).

Two of these were added late, after a review (`0eb56b9c23`, "guard two shared-state writes the fork
left unguarded"): `Compilation.addLinkLib`, which Sema calls for `extern "lib"` on Windows targets and
which appends to `windows_libs`; and the store to an existing function's `zir_body_inst` (below).

### A lock that is not enough by itself: `@embedFile`

`embedFile` adds to `zcu.embed_table` under the side lock and returns an index. `zirEmbedFile` then
read the entry through a pointer into the table, after the lock was released. Another thread adding
a file at that moment can grow the table and free that memory. Fix `ee2fa93ff1` copies the entry
under the lock:

```diff
// src/Sema.zig:12967ff, zirEmbedFile
-    const result = ef_idx.get(zcu);
+    // A copy, made under the lock: `embedFile` on another analysis thread may move the table.
+    const result = result: {
+        Zcu.SemaParallel.lockSide(zcu);
+        defer Zcu.SemaParallel.unlockSide(zcu);
+        break :result ef_idx.get(zcu).*;
+    };
```

The general lesson: a pointer into a growable table is only valid while the lock is held.

## Group 2: the InternPool

Recall from chapter 2: each thread has its own lists (items, extra, navs, maps, ...), only the owner
appends, and lookups go through sharded hash maps. Upstream made this safe for "1 analysis thread
plus N codegen threads". N analysis threads hit cases that design never had to handle.

### 2a. Lost writes while the owner grows its list

Some fields are written in place by threads other than the owner: `resolveNav` writes a Nav's type
and value, `setWantNavAnalysis` writes a Nav's flags, the `Func` setters write branch quota and
analysis bits. Meanwhile the owner may grow the same list: allocate a bigger buffer, copy, publish.
In upstream, the copy happened **before** taking the list's mutex:

```diff
// src/InternPool.zig:1238-1255, Local list setCapacity
                     const len = mutable.mutate.len;
+                    // Other threads write existing elements in place while holding this mutex
+                    // (`resolveNav`, `setWantNavAnalysis`, the `Func` setters). The copy must be
+                    // under the same lock as the release, or a write that lands in the old
+                    // buffer after its element was copied is lost (issue #7: seen as a `null`
+                    // `Nav.resolved` right after `resolveNav`).
+                    mutable.mutate.mutex.lockUncancelable(io);
+                    defer mutable.mutate.mutex.unlock(io);
                     if (len > 0) {
                         ...memcpy old -> new...
                     }
-                    mutable.mutate.mutex.lockUncancelable(io);
-                    defer mutable.mutate.mutex.unlock(io);
                     mutable.list.release(new_list);
```

In the running example: the Nav for `limit` was created when the main thread scanned `main.zig`, so
it lives in the main thread's `navs` list. T2 is the thread that analyzes `limit` and calls
`resolveNav`, which writes `limit`'s type and value into that list. At the same moment the main
thread, busy with other work, creates a new Nav, and its list is full:

![The owner copies its list, T2 writes limit into the old buffer, then the owner publishes the new buffer, where limit has no value](img/05-lost-write.svg)

1. The main thread copies every element, `limit` included, to a new, bigger buffer. No lock yet.
2. T2 takes the list mutex and writes `limit`'s type and value, into the old buffer, which is still
   the published one.
3. The main thread takes the mutex and publishes the new buffer. It holds the copy from step 1, made
   before T2's write.

Every later read of `limit` sees `resolved == null`, although `resolveNav` finished. With the fix,
step 1 also runs under the mutex, so T2's write happens either before the copy (and is copied) or
after the publish (and lands in the new buffer). Commit `b351e057a7` saw it
about 1 run in 50 at 4 threads as `panic: attempt to use null value` in `analyzeExportSelfNav`, and
0 in 80 after the fix. The same commit found that the two Nav writers took the `extra` mutex instead
of the `navs` mutex:

```diff
// src/InternPool.zig:11528ff, resolveNav (setWantNavAnalysis is the same)
-    local.mutate.extra.mutex.lockUncancelable(io);
-    defer local.mutate.extra.mutex.unlock(io);
+    local.mutate.navs.mutex.lockUncancelable(io);
+    defer local.mutate.navs.mutex.unlock(io);
```

Then commit `566deda5ed` audited every other in-place write against that rule. Type resolution
writes field types, alignments, offsets, default values, names and enum tag values into the `extra`
list of the thread that created the type, without the mutex. It adds helpers that take it:

```zig
// src/InternPool.zig:12628-12646
pub fn extraMutex(ip: *InternPool, tid: Zcu.PerThread.Id) *Io.Mutex {
    return &ip.getLocal(tid).mutate.extra.mutex;
}
pub fn setElem(ip: *InternPool, io: Io, slice: anytype, index: usize, value: ...) void {
    const mutex = ip.extraMutex(slice.tid);
    mutex.lockUncancelable(io);
    defer mutex.unlock(io);
    slice.get(ip)[index] = value;
}
```

plus `clearMap` and a locked `addFieldMapElem` behind `addFieldName`/`addFieldTagValue`. The commit
says a lost `field_defaults` write was a "missing struct field" error, and that after the fix 0 of
1,100 runs at 8 threads differed from the one-thread result. The call sites are the changes in
`src/Sema/type_resolution.zig` and `src/Sema/LowerZon.zig`.

`0eb56b9c23` applied the same rule to `getFuncDecl`/`getFuncDeclIes`, which store into an existing
function's `zir_body_inst` (only after a lost ZIR instruction on an incremental update):

```diff
-            zir_body_inst_ptr.* = key.zir_body_inst;
+            const extra_mutex = ip.extraMutex(gop.existing.unwrap(ip).tid);
+            extra_mutex.lockUncancelable(io);
+            defer extra_mutex.unlock(io);
+            @atomicStore(TrackedInst.Index, ip.funcDeclInfo(gop.existing).zirBodyInstPtr(ip), key.zir_body_inst, .release);
```

### 2b. Half-built types (issue #6, P5)

Two files both use `List(u8)`. Both threads call the same generic function at once. Thread 1 creates
the struct type: the pool publishes it in its map right away, but its name and namespace are only
filled in later by `finish`. Thread 2's lookup finds it and reads the unfinished namespace: a crash
or a wrong name.

The fix uses the namespace field as a "being built" marker, and makes lookups of container types
wait until it is set:

```diff
// src/InternPool.zig, in all eight get*Type functions (getDeclaredStructType shown)
-    var gop = try ip.getOrPutKey(gpa, io, tid, .{ .struct_type = .{ .declared = .{
+    var gop = try ip.getOrPutContainerKey(gpa, io, tid, .{ .struct_type = .{ .declared = .{
         ...
     if (gop == .existing) return .{ .existing = gop.existing };
+    wip_depth += 1;
+    errdefer wip_depth -= 1;
 ...
-                .namespace = undefined, // set by `finish`
+                .namespace = building_namespace, // set by `finish`; other threads wait until then
```

```zig
// src/InternPool.zig:7202-7217
fn getOrPutContainerKey(ip, gpa, io, tid, key: Key) Allocator.Error!GetOrPutKey {
    while (true) { // ends: the type is finished, or this thread is the one to build it
        var gop = try ip.getOrPutKey(gpa, io, tid, key);
        if (gop != .existing) return gop;
        const existing = gop.existing;
        gop.deinit();
        if (ip.waitTypeFinished(io, existing)) return .{ .existing = existing };
    }
}
```

`waitTypeFinished` (`src/InternPool.zig:9064`) returns true once the type is finished, false if its
builder gave up (then the caller looks up again and may become the builder). `finish` stores the real
namespace with `.seq_cst` and then wakes waiters:

```zig
// src/InternPool.zig, WipContainerType.finish
        // Publishes the type to threads waiting in `waitTypeFinished`. `.seq_cst` because the
        // waiter increments `wip_wait.waiters` and then loads this word; with weaker orderings
        // both sides could miss the other's store and the waiter would sleep forever.
        @atomicStore(u32, &extra_items[wip.namespace_index], @backingInt(namespace), .seq_cst);
        wip_depth -= 1;
        ip.wakeTypeWaiters();
```

Walkthrough with the running example. `first` and `second` both evaluate `Pair(u32)`. The comptime
call is memoized, but neither thread has finished it yet, so both run it:

| Step | T1 (in `first`) | T2 (in `second`) | The type in the InternPool |
|---|---|---|---|
| 1 | `getDeclaredStructType` with key (the `struct` instruction in `Pair`, captures `[u32]`): not found, so T1 adds it and becomes the builder. `wip_depth` = 1. | | published, namespace = `building_namespace` |
| 2 | names it `main.Pair(u32)`, creates its namespace, scans its declarations; units queued meanwhile are `held` | same lookup finds the key: `.existing`. `getOrPutContainerKey` calls `waitTypeFinished`: not finished, so T2 adds 1 to `waiters` and sleeps | still building |
| 3 | `finish`: stores the real namespace (`seq_cst`), `wip_depth` = 0, sees `waiters` = 1 and broadcasts | | finished |
| 4 | releases its held units | wakes, sees it finished, returns `.existing`: the same type index T1 got | one type, two users |

Without the wait, T2 would have read the namespace in step 2 while it was still unset. Upstream's code
left it `undefined` there, so the read could crash or give a wrong name.

The handshake works like this. Waiter: add 1 to `waiters`, then read the namespace. Builder: write
the namespace, then read `waiters`. With sequential consistency at least one side sees the other's
write, so either the waiter sees the finished type, or the builder sees a waiter and broadcasts.

**The cancel bug** (`040f032458`). `cancel` (a type with a compile error) did not keep to that
handshake. Its state change is the `.removed` tag, which upstream's `remove` stores with `.unordered`,
so the builder could read `waiters == 0` before a waiter saw the tag, and the waiter slept forever.
`cancel` now always takes the wait mutex and broadcasts (`src/InternPool.zig:9138ff`), and `remove`
never reuses a slot while threads run, because another thread may still hold that index:

```diff
// src/InternPool.zig:10081ff
-    if (unwrapped_index.tid == tid) {
+    if (unwrapped_index.tid == tid and !ip.parallel_active) {
```

**Rule W1.** A thread that has published a type but not finished it (`wip_depth > 0`) must never wait
for another thread. Otherwise: T1 builds type X and waits for unit U; T2 owns U and waits for type X.
Deadlock, and the cycle check of chapter 3 cannot see it, since type waits are not in `waiting_on`.
`waitFor` therefore defers instead of waiting when `wip_depth > 0`, and `waitTypeFinished` asserts
`wip_depth == 0`. `wip_depth` is a `threadlocal` counter (`src/InternPool.zig:9031`).

File root types have the same shape: two threads importing `c.zig` both try to create its root
struct, and upstream asserted the loser could not exist (`.existing => unreachable`). Now the loser
just records the existing one, and `setFileRootType`/`fileRootType` use atomic store/load
(`src/Zcu/PerThread.zig` `ensureFilePopulated`, `src/Zcu.zig:4727`).

Note: issue #6 planned to compute names before publishing and remove `setName`. The code kept
`setName` and the `building_namespace` marker instead; units queued during the build are held
(chapter 3, step 9) so nobody reaches the type except through the waiting lookup.

### 2c. Deadlock on shard locks: `multi_key_mutex`

`getFuncDeclIes` and `getFuncInstanceIes` (a function plus its inferred error set) hold up to four
shard locks at once, in whatever order the keys hash to. Two threads doing that can each hold a shard
the other needs. While threads run, these two functions first take one extra mutex, so at most one
thread holds more than one shard lock:

```diff
// src/InternPool.zig:9503ff, getFuncDeclIes (getFuncInstanceIes is the same)
+    // Holds up to four shard locks at once; see `multi_key_mutex`.
+    if (ip.parallel_active) ip.multi_key_mutex.lockUncancelable(io);
+    defer if (ip.parallel_active) ip.multi_key_mutex.unlock(io);
```

**The bug in its flag** (`9b55c1f4e9`). `parallel_active` was a global variable. But one process
holds several intern pools: compiler-rt, libc and other runtime pieces are compiled by tasks while the
main program is analyzed. The main program's workers starting or stopping changed the flag for all of
them, so a call in compiler-rt could lock with the flag false and unlock with it true. It is now a
field of each pool (`src/InternPool.zig:36`).

### 2d. Smaller InternPool fixes found by threads

- **`zirBodyInstPtr` used the wrong thread's list.** For a generic instance, the index points into
  the generic function's storage, which belongs to the thread that created the generic function, not
  the instance. Harmless with one analysis thread, since it is always the same thread:

  ```diff
  // src/InternPool.zig:2346ff
  -            const extra = ip.getLocalShared(func.tid).extra.acquire();
  +            const owner_tid = if (func.generic_owner == .none) func.tid else func.generic_owner.unwrap(ip).tid;
  +            const extra = ip.getLocalShared(owner_tid).extra.acquire();
  ```

- **`get()` could add a key twice.** In three places `get` releases its slot, interns something
  else, then looks the key up again. Another thread may have added the key meanwhile, so the code now
  returns the existing one (`if (gop == .existing) return gop.existing;`).
- **Lock-free "wanted" check.** `wantsRuntimeFnAnalysis` and `wantsNavAnalysis` read a bit without a
  lock; the writer stores it atomically (`src/InternPool.zig:13280ff`). Used by the queueing fast path
  of chapter 3.
- **At least 64 shards** (`min_shards`, `src/InternPool.zig:6329`). Upstream used one shard per
  thread id, rounded up. Shards only partition the hash maps, so their number is free; 64 means N
  threads rarely meet on one shard lock (issue #11, change 4).

## Group 3: source files loaded lazily

After the fork's base, upstream (`8fee82026e`) started freeing every file's source and AST after
AstGen and loading them again when an error message needs them. `File.getSource`/`getTree` write
`file.source`/`file.tree` without a lock, and two Sema error paths call them. The research in
`doc/upstream-progress.md` (1.7) found this by reading. Commit `817ebbbd29` added one mutex:

```diff
// src/Zcu.zig:1106ff
     pub fn getSource(file: *File, zcu: *const Zcu) GetSourceError![:0]const u8 {
+        const mutex = &@constCast(zcu).lazy_file_mutex;
+        mutex.lockUncancelable(zcu.comp.io);
+        defer mutex.unlock(zcu.comp.io);
+        return file.getSourceLocked(zcu);
+    }
```

and `getTree` holds the same lock and calls `getSourceLocked`. This is the only lock in this chapter
taken with one thread too; it is uncontended then.

## A bug threads exposed outside analysis: Dwarf2

`686dbf2bf6`: in the debug info writer, `refAbbrevCode` can grow the mapped output file and move its
buffer. The old code took a slice of the buffer first (it was evaluated first in the argument list),
then called `refAbbrevCode`, then wrote through the stale slice. Upstream's fixed order never
triggered it; shuffled and threaded orders did (segfault in `leaveInlineFuncInner`,
`test/sema_order/symbols.zig` with `shuffle:14`):

```diff
// src/link/Dwarf2.zig:1050ff (and two more places)
-            if (debug.is_empty) std.leb.writeUnsignedFixed(
-                AbbrevCode.decl_size,
-                di_w.buffered()[0..AbbrevCode.decl_size],
-                @intCast(try dwarf.refAbbrevCode(di_nw.mf, debug.empty_abbrev_code)),
-            ) else ...
+            if (debug.is_empty) {
+                // `refAbbrevCode` can grow the file and move the buffer: take the slice after it.
+                const abbrev_code = try dwarf.refAbbrevCode(di_nw.mf, debug.empty_abbrev_code);
+                std.leb.writeUnsignedFixed(AbbrevCode.decl_size, di_w.buffered()[0..AbbrevCode.decl_size], @intCast(abbrev_code));
+            } else ...
```

## Known weak spot

`InternPool.wip_depth` and `SemaParallel.current_tid` are `threadlocal`. Under `std.Io.Evented`, a
task that blocks can resume on another OS thread, so a thread-local value would belong to the wrong
task. `doc/remaining-gaps.md` item 3.10 lists this as "found by reading, not reproduced".
`semaWorkerCount` returns 1 unless `io_mode` is `.threaded`, which keeps workers off in that mode.
