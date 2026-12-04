# 2. How stock Zig analyzes code

This chapter has no fork code. It defines the words the rest of the notes use.

## The terms

**ZIR** (Zig Intermediate Representation). The output of AstGen for one file. It is untyped: it
says "call `foo` with these arguments" but not what type anything has. Instructions are stored in
source order, which the fork uses later as a sort key.

**Sema.** The semantic analyzer, `src/Sema.zig` (about 36,000 lines). It reads ZIR and decides types,
evaluates `comptime` code, and for each runtime function writes **AIR**.

**AIR** (Analyzed Intermediate Representation). Typed instructions for one function body. Code
generation reads AIR.

**InternPool** (`src/InternPool.zig`). One big table that holds every type and every compile-time
value exactly once. Asking for `[]const u8` twice gives the same `InternPool.Index` both times, so
comparing types is comparing two integers. It also holds strings (names) and Navs.

**Nav** ("named addressable value"). A declaration such as `const x = 5;` or `fn f() void {}`. A
Nav has a name, a fully qualified name (fqn) like `std.mem.eql`, and once analyzed a type and value.

**Zcu** (Zig compilation unit, `src/Zcu.zig`). The state of compiling one Zig program: all files,
all errors, the InternPool, the work queue.

**AnalUnit.** One piece of analysis that is done separately. There are seven kinds:

```zig
// src/InternPool.zig:440-452 (upstream code)
pub const AnalUnit = bitpack struct(u64) {
    kind: Kind,
    id: u32,

    pub const Kind = enum(u32) {
        @"comptime",      // the body of a `comptime { ... }` block
        nav_val,          // the value of a declaration
        nav_ty,           // the type of a declaration
        type_layout,      // the size and field offsets of a struct, union or enum
        struct_defaults,  // the default field values of a struct
        func,             // the body of a runtime function
        memoized_state,   // builtin state, such as types from `std.lang`
    };
```

## How one thread analyzes

Take the running example from chapter 1 (`main.zig` with `limit`, `Pair`, `first`, `second`, and
`util.zig` with `computeLimit`). These are the units that matter, and what each needs:

![func first needs nav_val limit and type_layout Pair(u32); func second needs those two, nav_val first and the anonymous struct's layout; nav_val limit needs nav_val computeLimit](img/02-units.svg)

Here is one thread working through it. The table shows the work queue (`outdated_ready`), the stack of
units in progress, and what is new in the InternPool after each step. The exact order of the first
steps is simplified; the shape is what matters.

| Step | What the thread does | Stack (outermost first) | Queue afterwards |
|---|---|---|---|
| 0 | Populates `main.zig`: scans its declarations and creates a Nav for each. `first` and `second` are exported, so their `nav_val`/`nav_ty` units are queued. | (empty) | `nav_val first`, `nav_val second` (and their `nav_ty`) |
| 1 | Picks `nav_val first`. Its value is a function; it is exported, so its body is queued. | `nav_val first` | `func first`, `nav_val second` |
| 2 | Picks `func first` (functions first). Sema meets `limit` and calls `ensureNavValUpToDate(limit)`. | `func first`, `nav_val limit` | same |
| 3 | `limit = util.computeLimit()` is a comptime call, so it needs `computeLimit`'s declaration, nested again. The call runs at compile time and gives 10. `limit`'s type, `u32`, is settled at the same time (its `nav_ty` unit). | `func first`, `nav_val limit`, `nav_val computeLimit` | same |
| 4 | Back in `first`: `Pair(u32)` is a comptime call that creates a new struct type. Its name is made from the call: `main.Pair(u32)`. Then `ensureTypeLayoutUpToDate` computes its layout (two `u32` fields). | `func first`, `type_layout Pair(u32)` | same |
| 5 | `first` is done. Its AIR goes to code generation; with LLVM, this thread builds its IR now. | (empty) | `nav_val second` |
| 6 | `nav_val second`, then `func second`. `first()` needs `nav_val first`: already done, returns at once. `limit`: done. `Pair(u32)`: the comptime call was memoized, so the same type comes back. | `func second` | (empty) |
| 7 | `@sizeOf(struct { x: u8 })` creates an anonymous struct type. Stock Zig names it `main.second__struct_N`, where N is the next value of a global counter (`Zcu.anon_name_counter`). | `func second`, `type_layout struct { x: u8 }` | (empty) |
| 8 | `second` is done; nothing is ready; analysis ends. | | |

So analysis is depth-first inside a unit: when unit A needs unit B, B is analyzed on the spot and A
continues when it returns. There are seven such `ensure*UpToDate` functions in
`src/Zcu/PerThread.zig`, one per kind. Each one checks "is this unit outdated?" and either returns
at once or analyzes it.

The **work queue** is two sets in `Zcu`: `outdated` (units that must be analyzed) and
`outdated_ready` (the subset whose inputs are ready). `findOutdatedToAnalyze` picks from
`outdated_ready`, functions first, then index 0 of the other set. The main loop, before the fork:

```zig
// src/Zcu/PerThread.zig, upstream version of the loop in `update`
while (try zcu.findOutdatedToAnalyze()) |unit| {
    const maybe_err: UpdateUnitError!void = switch (unit.unwrap()) {
        .@"comptime" => |cu| pt.ensureComptimeUnitUpToDate(cu),
        .nav_ty => |nav| pt.ensureNavTypeUpToDate(nav, null),
        .nav_val => |nav| pt.ensureNavValUpToDate(nav, null),
        // ... the other four kinds
    };
    ...
}
```

The same names (`outdated`, "potentially outdated", dependencies) also drive **incremental
compilation**: on a later update, units whose inputs changed are marked outdated and analyzed again.
On a first build every unit is simply new.

## The "in progress" stack and dependency loops

Stock Zig keeps one global map, `Zcu.analysis_in_progress`, of the units currently being analyzed,
outermost first. When Sema is about to enter a unit that is already on that stack, it has found a
dependency loop:

```zig
const A = struct { b: B };
const B = struct { a: A };   // A's layout needs B's, which needs A's
```

`Sema.failWithDependencyLoop` walks the stack from the repeated unit to the top and reports the
loop. Note that which unit the message starts from depends on where analysis entered the loop.

## The InternPool and threads

The InternPool is already partly ready for several writers. Upstream added this in 2024 (PR #20528)
so that code generation could run on other threads. The design:

- Each thread id (`PerThread.Id`, a small integer) has its own **Local**: its own lists of items,
  extra data, strings, Navs and so on. A thread only appends to its own lists, so appending needs
  no lock against other threads.
- An `InternPool.Index` encodes **which thread created the item** in its top bits, plus the position
  in that thread's list.
- The hash map that finds existing items is split into **shards**, each with its own lock.

In the walkthrough above everything ran on the main thread, so every item it created (the value 10,
the function values of `first` and `second`, the types `main.Pair(u32)` and the anonymous struct, the
strings for their names) sits in the main thread's lists, and every index carries the main thread's id.
Now imagine two threads. If thread 2 happens to create `main.Pair(u32)`, the type lands in thread 2's
list and its index has thread 2's id in its top bits; on the next run thread 1 might create it, and
the index differs, although the type is the same.

Two consequences matter later:

1. **An index is not stable across runs.** If thread 3 creates a type on one run and thread 5 on the
   next, the index differs. Anything printed from an index (old symbol names like `__anon_4211`)
   differs between runs. Upstream says so itself in commit `2a122576c3`: indices "are not planned to
   ever be deterministic."
2. **A list can be grown by its owner while another thread writes into it.** The owner copies the
   list to a bigger buffer; a write to the old buffer at that moment is lost. Chapter 5 covers the
   bugs this caused.

## Thread ids

`-j n` gives exactly n thread ids: the main thread plus n - 1 pool threads (`main.zig`,
`setThreadLimit`). Every thread that touches the InternPool needs an id. The linker thread keeps one
for the whole update. This is why the fork needs `-j` of at least 3 to run 2 analysis threads.

## What upstream already runs in parallel

From `doc/upstream-progress.md` section 1.2: AstGen per file, C objects and libraries, N code
generation threads for self-hosted backends (since 0.15), one linker thread. Analysis: one thread.
LLVM IR building: one thread, on the analysis thread.
