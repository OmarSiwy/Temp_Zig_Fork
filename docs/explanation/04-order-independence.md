# 4. Results must not depend on thread timing

## The idea

With one thread, analysis order is fixed: the same source always gives the same order, so the same
output. Some results in stock Zig depend on that order. Nobody notices, because the order never
changes. With N threads the order changes on every run, and those results start to vary: the same
program could compile on one run and fail on the next. That is the main objection upstream raised
against an earlier parallel fork (Bun's): mlugg wrote that it needs language changes "to implement
this feature without an avalanche of bugs and inconsistencies" (`doc/upstream-progress.md` 1.5).

Issue #3 (P2) first found these places using one thread and a shuffled order, and issue #5 (P4) and
#8 (P7) fixed them. Everything in this chapter is switched on by one flag,
`zcu.sema.order_independent`:

```zig
// src/Zcu/SemaParallel.zig:358
s.order_independent = config.order_independent or config.threads > 1 or config.order != .default;
```

`config.order_independent` is set when the thread count was chosen automatically (chapter 6). So with
an explicit `--sema-threads=1` the flag is off and output is stock Zig's.

There are five groups of order-dependent results. For each: the problem, the fix, the code.

## 1. Error integers and error-set order

### Problem

Stock Zig numbers error names in the order they are first used (`InternPool.getErrorValue`). Issue
#3's example, checked on the baseline compiler:

```zig
const x = @intFromError(error.Aaa);
const y = @intFromError(error.Bbb);
comptime { @compileLog(x, y); } // prints 1, 2
```

Change the last line to `@compileLog(y, x)` and it prints 1, 2 again: now `y` is 1. The order of
names inside an error set also follows the order the strings were interned. `test/sema_order/error_order.zig`:

```zig
const first: anyerror = error.Zed;
const E = error{ Late, Early, Zed };
comptime {
    @compileLog(first);
    for (@typeInfo(E).error_set.error_names.?) |name| @compileLog(name);
    @compileLog(@intFromError(error.Late));
}
```

Issue #5 notes: with the first line the log prints `Zed, Late, Early`; without it, `Late, Early, Zed`.

### Fix: number every error name before analysis

Before analysis starts, on the main thread, walk the ZIR of every alive file (sorted by path) and
intern every error name in instruction order:

```zig
// src/Zcu/PerThread.zig:358-406 (new), trimmed
fn seedErrorNames(pt: Zcu.PerThread) Allocator.Error!void {
    assert(pt.tid == .main);
    ...sort `files` by (root, sub_path)...
    for (files) |file_index| {
        const zir = zcu.fileByIndex(file_index).zir orelse continue;
        const switch_payloads_valid = !zir.hasCompileErrors();
        for (tags, datas, 0..) |tag, data, i| switch (tag) {
            .error_value, .ret_err_value => try pt.seedErrorName(zir.nullTerminatedString(data.str_tok.start)),
            .error_set_decl => { ...every name in the set... },
            .switch_block, .switch_block_ref, .switch_block_err_union => if (switch_payloads_valid) {
                ...every `error.X` used as a switch prong item...
            },
            else => {},
        };
    }
}
```

It is called once per update: `if (zcu.sema.order_independent) try pt.seedErrorNames();`
(`src/Zcu/PerThread.zig:290`).

Now each name gets the same integer and the same string index on every run, whichever thread reaches
it first. For `error_order.zig`, assuming its ZIR instructions follow the source (the same assumption
the fork's sort key makes):

| Seeding step | Instruction | Names numbered |
|---|---|---|
| 1 | `error_value` for `error.Zed` in `const first` | `Zed` = 1 |
| 2 | `error_set_decl` for `error{ Late, Early, Zed }` | `Late` = 2, `Early` = 3 (`Zed` already has a number) |
| 3 | `error_value` for `error.Late` in the last `@compileLog` | nothing new |

After that, whichever thread analyzes the `comptime` block first, `@intFromError(error.Late)` is 2 and
the error set lists `Zed, Late, Early` (sets are sorted by string index, and seeding interned the
strings in this order, unless something interned one of them earlier; issue #5 lists that as a risk
and plans an assertion for it). Remove the first line and the numbering, and the output,
changes in the same way it does in stock Zig, because it now follows the source.

**The bug behind `switch_payloads_valid`** (`74c464a276`): AstGen drops a declaration that has an
error, but its instructions stay; a switch inside it may have no payload. Reading it crashed the
compiler on files with simple mistakes, found by `test-errors` with `ZIG_SEMA_THREADS=8` (4 of its 8
failures).

**What it does not cover:** names that exist only at comptime, such as `@field(anyerror, "E" ++ "x")`,
or `anyerror.Foo`, which ZIR cannot tell apart from any other field access. That is "allowed
difference 1" in `doc/parallel-sema.md`.

**Visible effect on `@errorFromInt`.** At comptime, stock Zig rejects an integer greater than the
number of names seen so far ("integer value '3' represents no error"). Since every name in the
program is numbered up front, the fork can accept an integer that stock Zig rejects. README.md lists
this as a known behavior change. Upstream would probably reject this approach (unanalyzed code now
affects the program, and counts toward `--error-limit`; `doc/upstream-progress.md` section 2, P4).

## 2. Output order: tests, assembly, exports, errors, compile logs

### Problem

These tables were filled in analysis order: the test list, global assembly, exports, codegen errors,
dependency loop errors, compile log lines. Global assembly order is not just cosmetic
(`test/sema_order/asm_order.zig`):

```zig
comptime { asm (".section .mysec,\"a\""); }
comptime { asm (".long 1"); }   // lands in .mysec only if it is emitted second
```

### Fix: one source-position key

```zig
// src/Zcu/SemaParallel.zig:1154-1170
pub const SortKey = struct {
    root: u32,           // which package root
    sub_path: []const u8,
    inst: u32,           // ZIR instruction index; instructions are in source order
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
```

The key never reads an InternPool index, since those differ between runs. It is used in:

- `sortOutputs` (`src/Zcu/SemaParallel.zig:1212`): the test list and global assembly, once after the
  serial tail.
- `processExports` (`src/Zcu/PerThread.zig:3846ff`): exporters are visited in source order, so export
  collision errors and the linker's export order are stable.
- `addDependencyLoopErrors` (`src/Zcu.zig:5233ff`): each loop is reported starting from its first unit
  in source order, and loops are sorted. This replaces an upstream TODO: "sort the dependency loops
  somehow to make the error bundle reproducible".
- `getAllErrorsAlloc` (`src/Compilation.zig:4264ff`): codegen, type and export errors are sorted.

### The generic-instance tie

Instances of one generic function report errors and `@compileLog` lines from the **same** source
position. Sorting by position leaves them tied. Commit `455e8eb3b8` first broke the tie by content
hash, which was stable but arbitrary, and broke the upstream test
`test/errors/compileLog_of_tagged_enum_doesnt_crash_the_compiler`, which expects source order. Commit
`54883e7da1` changed it to "the order in which each instance is first referenced", walking up the
reference chain until the positions differ:

```zig
// src/Zcu/SemaParallel.zig:1133-1152
pub fn orderReportingUnits(zcu, refs, a: AnalUnit, b: AnalUnit) std.math.Order {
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
```

This is why `@compileLog` output can still differ from stock Zig: stock Zig prints those tied lines
in work-queue order, which is not always first-reference order.

## 3. Branch quotas of generic functions

### Problem

`test/sema_order/quota.zig`:

```zig
fn spin(comptime n: u32) void {
    comptime var i: u32 = 0;
    inline while (i < n) : (i += 1) {}
}
fn a() void { @setEvalBranchQuota(10_000); spin(5000); }
fn b() void { spin(5000); } // default quota is 1000
export fn entry_b() void { b(); }
export fn entry_a() void { a(); }
```

Each caller raises the instance's stored quota to its own, and the instance body reads the quota when
its analysis starts. If `spin(5000)`'s body runs after `a` was analyzed, it compiles. If it runs
first, it fails with "evaluation exceeded 1000 backwards branches". Issue #5 says moving `b` above
`a` with no other change makes the stock compiler accept it. This is upstream issue #22410, which
mlugg calls a bug because it "disallows parallelizing semantic analysis".

### Fix: retry the failure after all callers

```diff
// src/Sema.zig:26372ff, emitBackwardBranch
     if (sema.branch_count > sema.branch_quota) {
+        // With `order_independent` (issue #5), the quota of a generic instance depends on which
+        // callers were analyzed first. Retry it in the serial tail, after every caller has run.
+        if (Zcu.SemaParallel.shouldDeferQuotaFailure(sema.pt.zcu, sema.owner)) {
+            Zcu.SemaParallel.markDeferring(sema.pt);
+            return sema.failTransitive(.dependency_loop);
+        }
```

Walking `quota.zig` through with two threads, in the unlucky order:

| Step | What happens | Stored quota of `spin(5000)` |
|---|---|---|
| 1 | T2 analyzes `b`, which calls `spin(5000)`: the instance is created with `b`'s quota | 1000 |
| 2 | T2 analyzes the instance's body. After 1000 backward branches, `emitBackwardBranch` would fail. `shouldDeferQuotaFailure` says yes (a generic instance, not in the tail), so the body is deferred instead. | 1000 |
| 3 | T1 analyzes `a`: `@setEvalBranchQuota(10_000)`, then the call raises the instance's stored quota | 10,000 |
| 4 | Workers stop. Serial tail: the body of `spin(5000)` runs again and reads the stored quota | 10,000: it compiles |

In the lucky order (step 3 before step 2) it compiles at once. Either way the result is "compiles".
With stock Zig on one thread the result depends on which of `a` and `b` comes first in the file.

`shouldDeferQuotaFailure` is true only for a generic instance, outside the serial tail. In the tail
every caller has run and raised the quota, so the retry sees the highest quota. A second failure is
reported normally.

**Nested instances** (`test/sema_order/quota_nested.zig`): `outer(5000)` calls `inner(5000)`. `outer`
compiles under any quota, and passes the quota it was analyzed with on to `inner`. If `outer` ran
before `a`, `inner` would stay at 1000 even in the tail. So every call from one generic instance to
another records an edge:

```diff
// src/Sema.zig, analyzeCall, after maxBranchQuota
+            if (zcu.sema.order_independent) switch (sema.owner.unwrap()) {
+                .func => |caller| if (zcu.funcInfo(caller).generic_owner != .none) {
+                    try Zcu.SemaParallel.noteQuotaEdge(pt, caller, func_instance);
+                },
+                else => {},
+            };
```

and before the retry, quotas are raised along the edges until nothing changes
(`raiseQuotasAlongEdges`, `src/Zcu/SemaParallel.zig:1081-1096`). It ends because quotas only rise and
only to values some caller already holds.

The result: the fork accepts programs that one thread rejects, but only programs whose result
already depended on declaration order. That is "allowed difference 4".

**A bug found here** (`1c23bcb25d`): only generic instances store a quota. For a plain function the
storage index is 0, and `branchQuotaUnordered` read word 0 of the creating thread's `extra` list: a
small constant on the main thread, arbitrary data on others. With threads, `@setEvalBranchQuota(1001)`
with a loop of 1003 compiled in 27 of 30 runs. The commit says it was found "because a test that I had
taken for allowed difference 4 gave different results in identical runs". The fix:

```diff
// src/InternPool.zig:2365ff
         pub fn branchQuotaUnordered(func: Func, ip: *const InternPool) u32 {
+            if (func.branch_quota_extra_index == 0) return 0;
```

with the test `test/sema_order/quota_plain_fn.zig`.

## 4. Made-up names: content hashes instead of counters

### Problem

Stock Zig names anonymous types and generic instances with a global counter
(`Zcu.anon_name_counter`). From issue #8:

```zig
fn id(comptime T: type, x: T) T { return x; }
export fn f(a: u8, b: u16) u32 {
    const n = @typeName(struct { a: u8 }); // "names.f__struct_2"
    _ = n;
    return @as(u32, id(u8, a)) + id(u16, b); // symbols id__func_0 and id__func_1
}
```

With threads, whoever gets there first takes the next number. An InternPool index cannot be used
instead, because it encodes the creating thread. And a printed name is not unique: two block-local
`const S = struct {...}` in one function both print as `f.S`.

### Fix: a content identity (`src/Zcu/Identity.zig`)

An **identity** is a 64-bit hash built only from content. Every index inside a key is replaced by the
identity of what it points to. The rules from the file header (`src/Zcu/Identity.zig:12-23`):

- Declared container type: file path, ZIR instruction, identity of each capture.
- Reified type: ZIR instruction plus `type_hash`, which Sema computes from identities.
- Declaration: identity of its namespace's owner type, then its name.
- Generic instance: its generic owner, its comptime arguments and its function type.
- Error set: its names, combined in an order-free way.
- Everything else: a tag, then each field, recursively. Strings are hashed with their length.

**Walkthrough: the anonymous struct in `second`.** In the running example, `@sizeOf(struct { x: u8 })`
creates a type with naming strategy "anon". Suppose the program also had a second anonymous struct in
`first` (say `struct { y: u16 }`), and two threads analyze `first` and `second`:

| | Run 1 | Run 2 |
|---|---|---|
| Who names first | T1 names `first`'s struct, then T2 names `second`'s | T2 names `second`'s struct first |
| Stock counter, `second`'s struct | `main.second__struct_N+1` | `main.second__struct_N` |
| Fork, `second`'s struct | `main.second__struct_<h>` | `main.second__struct_<h>`, the same `<h>` |

N is whatever the counter held; `<h>` stands for 16 hex digits, which I did not compute. How the fork
gets `<h>`, in `setTypeName` → `Identity.ofUnfinishedType`:

1. The key of a declared struct type in the InternPool is (ZIR instruction, captures). For this struct
   the instruction is the `struct_decl` inside `second` in `main.zig`; it captures nothing.
2. The identity hashes the *content* of that key: the file's path and the instruction's position in the
   file instead of the InternPool index of the tracked instruction, and the identity of each capture
   (none here).
3. Neither part depends on which thread created what, so `<h>` is the same on every run and with any
   thread count. `@typeName(struct { x: u8 })` shows it.

`Pair(u32)` is not affected: its naming strategy is "func", so its name `main.Pair(u32)` is printed
from the call's arguments, not from a counter. A generic *function* instance would be: `fn id(comptime
T: type, x: T) T` called as `id(u8, a)` becomes `id__func_0` in stock Zig (a counter) and
`id__func_<16 hex>` in the fork, hashed from the generic function, the comptime argument `u8`, and the
instance's function type.

The function type matters: `show(@as(u8, 1))` and `show(@as(u16, 1))` (with `x: anytype`) have no
comptime arguments, and differ only in their function type.

Names now look like this:

```diff
// src/InternPool.zig:9973ff, finishFuncInstance
-    const nav_name = try ip.getOrPutStringFmt(gpa, io, tid, "{f}__func_{d}", .{
-        fn_owner_nav.name.fmt(ip), anon_name_counter.*,
-    }, .no_embedded_nulls);
-    anon_name_counter.* += 1;
+    var nav_name = switch (name_suffix) {
+        // Atomic: analysis threads may create instances at the same time.
+        .counter => |counter| try ip.getOrPutStringFmt(gpa, io, tid, "{f}__func_{d}", .{
+            fn_owner_nav.name.fmt(ip), @atomicRmw(u32, counter, .Add, 1, .monotonic),
+        }, .no_embedded_nulls),
+        .hash => |hash| try ip.getOrPutStringFmt(gpa, io, tid, "{f}__func_{x:0>16}", .{
+            fn_owner_nav.name.fmt(ip), hash,
+        }, .no_embedded_nulls),
+    };
```

The `hash` comes from `instanceIdentity` in `src/Sema.zig:35698`. Anonymous types go through
`setTypeName` (`src/Sema.zig:35716ff`), which uses `Identity.ofUnfinishedType` when the flag is on
and the old counter (now atomic) otherwise. So `f__struct_2` becomes `f__struct_0274335d958f92ac`.

A type inside a generic function that captures nothing is the same type for every instance. Stock Zig
names it after whichever instance created it first. With the flag on, it is named after the generic
function instead (`setTypeName`, the `name_ctx` block).

Reified types (`@Struct`, `@Enum`, anonymous struct literals) are found in the InternPool by ZIR
instruction plus `type_hash`. Upstream computes that hash from raw indices. The fork's `TypeHasher`
(`src/Sema.zig:35564`) hashes identities instead when the flag is on. Two bugs here:

- `c87d990ec6`: without the string length in the hash, two reified enums with fields `ab, c` and
  `a, bc` got one `type_hash`, so the pool returned one type for both. The test is `check_reify` in
  `test/sema_order/run.sh`.
- `46e0b27efb`: past 512 levels (a long comptime linked list) the identity returned a constant for
  the rest of the value, and where that happened depended on the cache. Now deep values are walked
  with an explicit list instead of recursion (`deepIdentity`, `src/Zcu/Identity.zig`).

Debug compilers also check that a reified type found by hash really has the requested fields
(`checkReified`, `src/Sema.zig`), and `--debug-reify-hash-collide` forces every hash to 0 to test that
check.

### Collisions: `NameClashTable`

64 bits can collide. Every made-up name is claimed once in `src/Zcu/NameClashTable.zig`. If something
else already holds it, the first update reports a compile error naming both, which says "try another
'--name-hash-seed=N'" (`addNameClashError`, `src/Compilation.zig`). `--name-hash-seed` changes every
identity. On later incremental updates the new thing gets `_g<update>` instead, because a type keeps
its old name while its ZIR instruction may have moved, so a new type can compute a name an old one
holds without any real collision.

## 5. AIR left behind by comptime calls

A comptime call that is not memoized yet appended its AIR to the caller's AIR; a memo hit appended
nothing. Which one happens depends on order, so later AIR instruction numbers did too, and with them
names of temporaries in the C backend. Commit `36dea6cf5a` drops that AIR (the result is interned, so
nothing refers to it):

```diff
// src/Sema.zig, analyzeCall
+        if (zcu.sema.order_independent) {
+            for (@backingInt(block_inst)..sema.air_instructions.len) |i| {
+                const inst: Air.Inst.Index = @fromBackingInt(@intCast(i));
+                _ = sema.base_allocs.remove(inst);
+                _ = sema.maybe_comptime_allocs.remove(inst);
+                _ = sema.unresolved_inferred_allocs.swapRemove(inst);
+            }
+            sema.air_instructions.shrinkRetainingCapacity(@backingInt(block_inst));
+            sema.air_extra.shrinkRetainingCapacity(air_extra_start);
+        }
```

The three `remove` lines came later (`d4f6b8c854`, "found in review"): `@TypeOf` bodies inside the call
track allocations by AIR index, and reusing those indices could attach a later store to the wrong
allocation.

## The builtins whose results change

From README.md "Known behavior changes" and `doc/parallel-sema.md` "Allowed differences". They apply
whenever the flag is on, which is the default (chapter 6). `--sema-threads=1` or `ZIG_SEMA_THREADS=1`
restores stock behavior.

| Builtin | Stock Zig | Fork default |
|---|---|---|
| `@typeName` of anonymous types and generic instances | `f__struct_2`, `id__func_0` (counter) | `f__struct_0274335d958f92ac`, `id__func_<16 hex>`. Declared types are unchanged. |
| `@compileLog` | lines from several instances of one function at one position in work-queue order | sorted by source position, ties by first reference |
| `@errorFromInt` at comptime | rejects integers of names not analyzed yet | accepts the integer of any error name in the program's files |
| `@intFromError`, `@typeInfo(E).error_set` order | first-use order | source order; still order-dependent for comptime-only names |
| `@setEvalBranchQuota` in generic instances | can fail depending on declaration order | a failure is retried after all callers |

Other allowed differences (`doc/parallel-sema.md`): which unit a dependency loop message starts from,
and "referenced by" notes through a shared comptime call (the references stay with whichever unit ran
the call first).
