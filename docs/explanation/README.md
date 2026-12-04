# How this Zig fork works, explained

These notes explain everything the fork changes in the Zig compiler. They are for learning only.

The fork is the branch `sync/upstream`: upstream Zig from Codeberg (master on 2026-12-04) plus every
commit of the fork. The fork's own changes are exactly `git diff upstream/master HEAD`. About 10,700
lines are added and 630 removed, in 105 files. Most of the logic is in a few places:

| File | What it holds |
|---|---|
| `src/Zcu/SemaParallel.zig` (new, 1,262 lines) | per-thread analysis state, claims, waiting, the worker loop, deferral, sorting |
| `src/Zcu/PerThread.zig` | the seven "make this unit up to date" functions, now going through claims |
| `src/InternPool.zig` | types published only when complete, locks for writes into other threads' lists |
| `src/Sema.zig` | content-hash names, the branch-quota retry, side-lock guards |
| `src/Zcu/Identity.zig` (new) | 64-bit content hashes used for names |
| `src/Zcu/NameClashTable.zig` (new) | detects two things that got the same made-up name |
| `src/Zcu/LlvmParts.zig` (new), `src/codegen/llvm.zig`, `src/zig_llvm.cpp` | N LLVM modules filled in parallel |
| `src/Compilation.zig`, `src/main.zig` | flags, thread count, LLVM flush and split |
| `src/link/*.zig` | sorted output for `-freproducible`, held link inputs |
| `test/`, `ci/`, `.github/workflows/` | order shuffling tests, LLVM, LTO and ELF checks, CI |

## Reading order

1. [01-the-problem.md](01-the-problem.md): why the compiler is slow and where the time goes.
2. [02-how-stock-zig-analyzes.md](02-how-stock-zig-analyzes.md): the vocabulary. AnalUnit, ZIR, AIR,
   Sema, Nav, InternPool, the work queue.
3. [03-several-threads.md](03-several-threads.md): claims, waiting, cycles, deferral and the serial tail.
4. [04-order-independence.md](04-order-independence.md): why results must not depend on thread
   timing, and the four builtins whose output changes because of it.
5. [05-shared-data-and-locks.md](05-shared-data-and-locks.md): every shared table, its lock, and
   the bugs that showed why each lock is needed.
6. [06-automatic-thread-count.md](06-automatic-thread-count.md): the default thread count and why the
   rules follow "not set explicitly".
7. [07-llvm.md](07-llvm.md): N LLVM modules, routing by identity, `-fllvm-split`, `-flto`, and the C++.
8. [08-reproducible-output.md](08-reproducible-output.md): `-freproducible`, sorting at flush, the ELF
   linker, and what is still off.
9. [09-incremental.md](09-incremental.md): threads on later incremental updates.
10. [10-ports.md](10-ports.md): the branches for 0.17.1 and 0.18.0-dev.349+d924f83bf.
11. [11-testing-and-ci.md](11-testing-and-ci.md): order shuffling, the test scripts, CI, the sync bot.
12. [12-upstream-and-what-remains.md](12-upstream-and-what-remains.md): what upstream does instead,
    and the open gaps.

Each chapter first explains the idea, walks a small example through it step by step, then shows the
code (trimmed diff hunks with `file:line` references into the current tree), then says what would
break without it.

Most walkthroughs use one running example, introduced in chapter 1: a `main.zig` with a declaration
`limit` that both exported functions `first` and `second` read, a generic `Pair(u32)` both use, and an
anonymous `struct { x: u8 }`, plus a `util.zig` with `computeLimit`. Each chapter follows it through
one more mechanism.

The diagrams in `img/` are SVG files in Excalidraw's hand-drawn style. They are generated from
`img/src/diagrams.mjs` by `img/src/draw.mjs`; `img/src/README.md` says how to regenerate them.
Line numbers are from `sync/upstream` at commit `941f08e2bb`.

## The whole story in one paragraph

Stock Zig runs semantic analysis (the stage that type-checks code and evaluates `comptime`) on one
thread, and with the LLVM backend it also builds all LLVM IR on that one thread. The fork lets N
threads analyze at once. Each unit of analysis is "claimed" by one thread; a thread that needs a
unit someone else holds waits for it, and if waiting would close a cycle the unit is "deferred" and
retried on one thread at the end. Because threads finish in a different order on every run, every
result that used to depend on analysis order had to be made order-free: made-up names use content
hashes instead of counters, error names are numbered from the source before analysis, outputs and
errors are sorted by source position, and branch-quota failures of generic functions are retried
after all callers ran. The shared data (mostly the InternPool) needed new locks, and several real
races were found by running the compiler and fixed. On the LLVM side the single module became N
modules ("parts"), each with its own lock, so the analysis threads do not queue on one IR builder;
the parts are then compiled separately (Debug), joined and re-split (release), or handed to a
ThinLTO link. Optional sorting at flush makes the output bytes the same on every run. The default
thread count is `-j` minus one, at most 8, and because that default can be 1 on a small machine,
the order-independent rules are on whenever the count was not set by hand. With 8 threads and
`-fllvm-parts=8` (parts are opt-in), a Debug build of the Zig compiler itself went from 67 s to 16 s
on an 8-core machine.
