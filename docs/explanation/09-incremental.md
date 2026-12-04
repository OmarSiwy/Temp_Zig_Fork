# 9. Incremental compilation with threads

## The idea

**Incremental compilation** (`-fincremental`, used by `zig build --watch`) keeps the compiler's state
between builds. After you edit a file, only the units affected by the edit are analyzed again. To
know which, every unit records its **dependencies** ("my result used the value of `N`"). After an
edit:

1. The changed files are diffed. Units whose inputs changed are marked **outdated**; units that
   depend on those are marked **potentially outdated** (PO).
2. Re-analyzing an outdated unit first deletes its old dependencies, errors and exports
   (`resetUnit`).
3. When it finishes, its dependents are told either "I changed" (they become outdated) or "I did not
   change" (their PO counter drops, and at zero they are known to be up to date).

On a first build all units are new, nothing is removed, nothing is invalidated. Later updates are
different: units remove and walk dependency lists while others run. Issue #10 gives the race:

```zig
// before the edit                  // after the edit
const N = 4;                        const N = 8;
fn f() [N]u8 { ... }                fn f() [N]u8 { ... }
fn g() usize { return N; }          fn g() usize { return N; }
```

`N`, `f` and `g` are outdated. Thread 1 finishes `N` and walks its dependents. Thread 2 is deleting
`f`'s old dependency on `N` from the same linked list. Without a lock the list breaks, and `g` may
never be re-analyzed: a stale binary with no error.

## Walkthrough: the running example after an edit

Build with `zig build-exe main.zig -fincremental --watch`, then change `util.zig` to `return 20;`.
Roughly (the exact dependency kinds are upstream's business and I simplify them):

| Step | What happens | Units outdated |
|---|---|---|
| 1 | The ZIR diff of `util.zig` (main thread) marks what depends on `computeLimit`'s source as outdated, and what depends on those as potentially outdated | `nav_val limit`; `nav_ty limit`, `func first`, `func second` potentially |
| 2 | `semaWorkerCount`: only a handful of units are outdated, far below 256 | one thread runs, as in stock Zig |
| 3 | `limit` is analyzed again: 20. Its value changed, so `markDependeeOutdated(nav_val limit)` turns `func first` and `func second` from "potentially" into "outdated". Its type is still `u32`, so the type unit reports "unchanged" (`markPoDependeeUpToDate`). | `func first`, `func second` |
| 4 | Both bodies are analyzed again and code is regenerated | none |

Now force threads, as the tests do, with `ZIG_SEMA_PARALLEL_UPDATE_MIN=1`. T1 takes `nav_val limit`
and T2 picks some other ready unit. The new locks matter at step 3: T1 walks the dependents of `limit`
under the graph lock and the side lock, while T2 may be inside `resetUnit` of another unit, deleting
that unit's old dependencies from the same lists. Without the locks that is the corrupted list of the
`N`/`f`/`g` example above. And the type/value pair matters: T1 settles `nav_ty limit` while analyzing the
value, and compares the new type with the old one it read *before* any other thread could store the
new one (race 2 below).

## When threads are used on later updates

Most edits touch a few units, and waking workers costs more than that. So later updates use workers
only above a threshold:

```zig
// src/Zcu/PerThread.zig, semaWorkerCount
    if (comp.config.incremental and zcu.generation > 0 and
        zcu.outdated.count() < zcu.sema.config.parallel_update_min) return 1;
```

`parallel_update_min` defaults to 256 (`--debug-parallel-update-min`, env
`ZIG_SEMA_PARALLEL_UPDATE_MIN`). Issue #10 says the plan was to replace 256 with a measured value; I
did not find that measurement in the repo.

Note that LLVM parts are 1 under incremental (`llvmPartCount`), and `-freproducible` cannot be combined
with `-fincremental`. So threaded incremental updates mean self-hosted backends.

## The changes

### The dependency graph under the graph and side locks

`markDependeeOutdated` and `markPoDependeeUpToDate` now take the graph lock (the claim mutex, which
also guards `outdated`, `potentially_outdated` and `outdated_ready`) and then the side lock (which
guards the InternPool's dependency lists):

```diff
// src/Zcu.zig:3342ff, markDependeeOutdated (markPoDependeeUpToDate is the same)
+    if (!zcu.comp.config.incremental) return; // nothing depends on anything
+    SemaParallel.lockGraph(zcu);
+    defer SemaParallel.unlockGraph(zcu);
+    SemaParallel.noteManyReady(zcu);
+    // The dependency lists are written under the side lock (`PerThread.addDependencyInner`,
+    // `resetUnit`). Lock order: graph, then side. ...
+    SemaParallel.lockSide(zcu);
+    defer SemaParallel.unlockSide(zcu);
```

The first line also helps non-incremental builds: there, nothing reads dependencies, so marking was
pointless work under a lock (`329f47f59a`). The same shortcut is in `addDependency`
(`if (!zcu.comp.config.incremental) return;`) and in `resetUnit`
(`if (zcu.sema.active and !zcu.comp.config.incremental) return;`).

`noteManyReady` tells the unlock code that an unknown number of units may have become ready, so it
wakes all idle workers instead of one.

### New dependencies are buffered per unit

Chapter 3, step 8: while a unit runs, its new dependencies go to the thread's `Pending` lists, and
`endUnit` applies them under one side-lock hold, before giving up the claim. The comment on `Pending`
(`src/Zcu/SemaParallel.zig:165-175`) explains why the delay cannot hide an invalidation: while workers
run, a walk over dependents skips units that are neither outdated nor PO, and a claimed unit is
neither from `beginUnit` until the workers stop.

### Namespace re-scans happen once

After an edit, a struct's list of declarations may need re-scanning (`ensureNamespaceUpToDate`).
Several threads may find the same outdated namespace. The fork stores a marker in
`Namespace.generation` so one thread scans and the others wait:

```zig
// src/Zcu/SemaParallel.zig:1012-1028
pub fn beginScan(zcu: *Zcu, generation: *u32) ScanStart {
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
```

```diff
// src/Zcu/PerThread.zig:4598ff, ensureNamespaceUpToDate
-    if (namespace.generation == zcu.generation) return;
+    // Several threads can find the same outdated namespace; one scans, the others wait (#10).
+    if (@atomicLoad(u32, &namespace.generation, .acquire) == zcu.generation) return;
+    const old_generation = switch (Zcu.SemaParallel.beginScan(zcu, &namespace.generation)) {
+        .up_to_date => return,
+        .mine => |old| old,
+    };
+    var new_generation = old_generation;
+    defer Zcu.SemaParallel.endScan(zcu, &namespace.generation, new_generation);
```

Waiting here is safe for the same reason as waiting for a half-built type: a scan never waits for a
unit (rule W1). If the scan fails, `endScan` writes back the old generation so the next caller retries
the scan and reports the same error.

## The four races of commit `235b0f0f2d`

Found while writing the stress tests, and fixed in one commit. The message says "Not reproduced yet",
meaning they were found by reading.

1. **A failed scan stored the marker as the old generation.** Later lookups then waited forever.
   `beginScan` now returns the value it replaced (the `.mine => |old|` above).
2. **`analyzeNavType` read the Nav after another thread could have overwritten it.** Then it compared
   the new type with itself and reported "unchanged", so dependents were never re-analyzed. The Nav is
   now read before the claim lock is released:

   ```diff
   // src/Zcu/PerThread.zig, ensureNavTypeUpToDate
        const was_outdated = zcu.clearOutdatedState(anal_unit);
   +    // Read this before `decide` releases the claim lock. Afterwards another thread which is analyzing
   +    // the value sees that this thread owns the type, leaves it alone, and overwrites the `Nav`; the
   +    // comparison with last update's type would then compare the new type with itself (issue #10).
   +    const nav = ip.getNav(nav_id);
   +    try begin.decide(was_outdated);
   ```

   and `analyzeNavType` takes the old Nav as a parameter instead of reading it again.
3. **A deferred unit told its dependents they were up to date.** The serial tail then repaired the
   unit but not them. Now deferring counts as "changed":

   ```zig
   // src/Zcu/SemaParallel.zig:497-499
   pub fn failureInvalidates(pt: Zcu.PerThread, prev_failed: bool) bool {
       return !prev_failed or isDeferring(pt);
   }
   ```

   used in place of upstream's `!prev_failed` in all `ensure*UpToDate` functions.
4. **`scanNamespace` removed from `test_functions` without the side lock.**

The type/value pairing from chapter 3 (`claimImplicit`) matters most here: for `const c = make();`,
analyzing the value also decides whether the type changed since the last update. If another thread
held the type unit and read the already updated type, it would conclude "unchanged" and leave
dependents stale. The test `test/incremental/parallel_type_value_pair` builds exactly that: 128 such
declarations, one user of each type and one of each value, and checks every user is re-analyzed.

## Other incremental fixes

- `d5c026cd54`: `Zcu.reset` runs before every update of a build that is not incremental (for example a
  second `update` over `--listen`). It called `SemaParallel.State.init`, which asserted no threads were
  allocated yet. Debug and ReleaseSafe compilers stopped there on the second update, even with one
  thread. `init` now frees the previous threads first.
- `ee30e697f0`: Dwarf2 drops the relocations of a declaration whose ZIR was lost
  (`resetNodeRelocs` in `lostTracking`), because the node shrinks and a leftover relocation would be
  written past its end.

## Tests

In `test/incremental/` (run by upstream's incremental test runner):

| Case | What it provokes |
|---|---|
| `parallel_wide_invalidation` | one constant used by many functions; all must be re-analyzed |
| `parallel_type_value_pair` | the type/value race above |
| `parallel_namespace_scan` | several threads finding one outdated namespace |
| `parallel_namespace_lost` | the scan of a dropped struct's namespace fails; the symptom of race 1 above would be a hang |
| `parallel_deferred_after_error` | a unit that failed last update is deferred this time; its users must run again (uses `--debug-defer-every=1`, so no threads or luck are needed) |
| `parallel_against_clean_build/` | after each update, output equals a clean build |

One upstream case was extended: `change_zon_file_no_result_type` gets a third update that only renames
a field of a ZON file to a name of the same length. Commit `273742166a` found, through the Debug check
of reified types (chapter 4), that upstream's `LowerZon` hashed the string indices of field names, so
this update got the old type. The fork hashes the names instead (`src/Sema/LowerZon.zig`).

`test/incremental_random.sh` generates random edit sequences with
`tools/gen_incremental_random_edits.py` (4 seeds, 50 edits each: change a constant, change a type,
rename, add or remove declarations, break a reference and repair it). The script computes the expected
output itself, so the expectation does not come from a compiler. Each case runs with one thread and with
eight. Commit `16c258bcf7` reports that `test-incremental` with `ZIG_SEMA_THREADS=4` and
`ZIG_SEMA_PARALLEL_UPDATE_MIN=1` gave the same pass/fail set as without threads (93 pass; 182 failed
either way in that container for lack of LLVM and other tools).

Open: `zcu.incremental_debug_state` is written without a lock (`--debug-incremental` with threads),
gap 3.4.
