# 1. The problem: where a Zig build spends its time

## The idea

A compiler does several jobs one after another. For Zig they are, roughly:

1. **Parse and AstGen.** Read each `.zig` file, parse it into a syntax tree (the AST), then turn the
   tree into ZIR, a simple untyped instruction list. Stock Zig already does this on all cores, one
   task per file.
2. **Semantic analysis ("Sema").** Walk the ZIR, work out every type, run every `comptime` block,
   instantiate generic functions, and produce AIR (typed instructions) for each function that will
   exist at run time. Stock Zig does this on **one thread**.
3. **Code generation.** Turn AIR into machine code. For the self-hosted backends (x86_64 and others)
   stock Zig already has N code generation threads. For the **LLVM backend** it is one thread: the
   analysis thread itself builds the LLVM IR for each function, because all functions go into one
   LLVM module behind one lock.
4. **LLVM optimization and emit.** LLVM optimizes the module and writes an object file. One thread.
5. **Linking.** One linker thread (LLD uses its own threads).

So in a Debug build with LLVM, steps 2 and 3 together run on one core while the other cores wait.
Upstream documents this itself: `src/Zcu.zig` says "Only accessed from the Sema thread", and
`src/target.zig` says the LLVM backend "does not support N separate threads because they would all
just be locking the same mutex to protect Builder" (quoted in `doc/upstream-progress.md` section 1.2).

## The running example

All chapters use one small program. It is made up for these notes (it is not a test in the repo),
small enough to follow by hand, and it touches every mechanism the fork changes:

```zig
// main.zig
const util = @import("util.zig");

const limit = util.computeLimit(); // a declaration with no type annotation

fn Pair(comptime T: type) type {
    return struct { a: T, b: T };
}

export fn first() u32 {
    const p: Pair(u32) = .{ .a = limit, .b = 1 };
    return p.a + p.b;
}

export fn second() u32 {
    return first() + limit * 2 + @sizeOf(Pair(u32)) + @sizeOf(struct { x: u8 });
}
```

```zig
// util.zig
pub fn computeLimit() u32 {
    return 10;
}
```

What makes it interesting:

- `first` and `second` are both exported, so both function bodies must be analyzed. They are
  independent work that two threads could do at the same time.
- Both read `limit`, so both need the same declaration. Chapter 3 follows what happens when two
  threads reach it at once.
- Both use `Pair(u32)`, a type made by calling a generic function at compile time. Chapter 5 follows
  two threads creating the same type.
- `second` uses an anonymous `struct { x: u8 }`, whose name stock Zig makes up with a counter.
  Chapter 4 follows how that name is chosen.
- `second` calls `first`, so with several LLVM modules one module must call into another
  (chapter 7).

## The example through the pipeline

Compile it in Debug with LLVM, `zig build-exe main.zig`, on stock Zig:

1. AstGen turns `main.zig` and `util.zig` into ZIR, one task per file, in parallel.
2. One thread analyzes everything: `first`'s body, `limit`, `computeLimit`, `Pair(u32)`, `second`'s
   body, the anonymous struct. After each function body, the same thread also builds that function's
   LLVM IR into the one LLVM module.
3. LLVM compiles that one module to an object file at O0, on one thread.
4. The linker links it.

With the fork, `--sema-threads=3 -fllvm-parts=3`: one thread can analyze `first` while another
analyzes `second`; each function's IR goes into the module ("part") its content hash picks; and the
parts are compiled at O0 at the same time. For a program this small the difference cannot be measured,
but for the Zig compiler (hundreds of thousands of units) it is the 67 s to 16 s in the table below.

![Stock Zig runs Sema and IR building on one core while others idle; the fork spreads them over three cores](img/01-pipeline.svg)

The fork attacks the long blue bar (analysis on N threads, IR built into N modules) and the LLVM
emit step (N modules compiled in parallel).

## The measured numbers

From `README.md`, building the Zig compiler itself (one module) on a Ryzen 7 8700F, 8 cores and
16 threads:

| Build of the Zig compiler | Default (1 thread, 1 part) | 8 threads, 8 parts |
|---|---|---|
| Semantic analysis only | 9.3 s | 2.6 s (3.5x) |
| Debug, LLVM | 67 s | 16 s (4.2x) |
| ReleaseFast, LLVM, default split | 447 s | 391 s (1.1x) |
| ReleaseFast, LLVM, `-fllvm-split=thin` | 447 s | 114 s (3.9x) |

How to read the table:

- **Analysis alone** gets 3.5x from 8 threads. It does not get 8x, because units depend on each
  other and threads wait (chapter 3). `doc/remaining-gaps.md` item 4.4 notes it stops scaling past
  8 threads (2.5 s at 16).
- **Debug** gets the most, 4.2x: analysis is parallel, IR building is parallel (8 parts), and LLVM
  compiles the 8 parts at O0 in parallel.
- **ReleaseFast, default split** barely gains. The parts are joined into one module and the LLVM
  optimizer runs on that one module on one thread, which is most of the 447 s. Only code generation
  after optimization runs in parallel (chapter 7).
- **ReleaseFast with `-fllvm-split=thin`** optimizes each part on its own thread with ThinLTO
  importing. It is 3.9x faster to build, but the optimizer inlines less across parts. How much
  slower the produced program is has not been measured (`doc/remaining-gaps.md` item 4.3).

An earlier table from commit `329f47f59a` (compiler self-analysis, best of 5 on a busy 8-core
machine) shows the effect of the lock work in chapter 5:

| threads | 1 | 2 | 4 | 8 |
|---|---|---|---|---|
| before that commit | 10.3 s | 7.7 s | 5.6 s | 6.0 s |
| after | 11.4 s | 6.6 s | 4.1 s | 3.0 s |

The commit message says one thread was 12.2 s against 11.9 s for upstream built the same way,
"within noise".

## Why measuring needs care

`doc/parallel-sema.md` ends with a warning: measure with a ReleaseFast compiler. A Debug compiler
records a stack trace for every allocation behind one lock, which serializes all threads. The first
parallel commit (`6e2b707933`) says exactly that: "No speedup measured yet. The 2-core timings were
taken with a Debug compiler, whose allocator serializes threads."

The fork has its own counters for this, `src/SemaStats.zig`, printed by `--debug-sema-stats`. They
live per thread (one cache line each) and count units per kind, claims, waits, wait time, deferrals,
idle time, lock-free hits and lock wait times:

```zig
// src/SemaStats.zig:15-35 (new file)
units: [kind_count]u64 align(std.atomic.cache_line) = @splat(0),
claims: u64 = 0,
claim_waits: u64 = 0,
claim_wait_ns: u64 = 0,
claim_waits_ready: u64 = 0,
claim_wait_ready_ns: u64 = 0,
deferrals: u64 = 0,
idle_ns: u64 = 0,
done_fast: u64 = 0,
graph_lock_ns: u64 = 0,
side_lock_ns: u64 = 0,
```

`ci/measure.sh` and `ci/measure-waits.sh` run the measurement workloads. The header of
`ci/measure-waits.sh` says "Nothing here was run by its author", so treat its numbers as not yet
collected.

## What the rest of the notes cover

The hard part is not starting threads. It is that the compiler was written assuming one analysis
thread, in three ways:

1. Global "what am I doing" state (one stack of units in progress, one progress node, one timer).
2. Shared tables written without locks.
3. Results that quietly depend on the order in which units were analyzed. With one thread that
   order is fixed, so nobody noticed. With N threads it changes on every run.

Chapter 2 explains how stock Zig analyzes. Chapter 3 shows how the fork runs it on N threads, and
chapters 4 and 5 deal with problems 3 and 2.
