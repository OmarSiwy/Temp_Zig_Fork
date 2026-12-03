# Parallel semantic analysis

`zig build-exe --sema-threads=N ...` analyzes with N threads. The default is 1,
which runs exactly the upstream code path. The plan and the reasons behind each
choice are in the fork's issues #1 to #12.

## When it runs in parallel

N threads are used only when all of these hold. Otherwise the compiler prints
nothing and analyzes on one thread:

- `-j` gives at least 3 threads (one stays with the linker).
- The build is not incremental (`-fincremental` arrives with P9).
- The backend is not LLVM (parallel LLVM arrives with P8).
- The backend generates code on its own thread, or there is no output file
  (`-fno-emit-bin`).

## Allowed differences from a one-thread build

With N > 1, results are the same as with one thread: same exit status and the
same error messages. The exceptions are the six below. Each of them already
depends on analysis order in upstream Zig, where moving a declaration within
a file can change it.

| # | Difference | Status in this branch |
|---|---|---|
| 1 | Error integers and error-set order, for error names that exist only at comptime (for example built with `@field`). | Can differ today. P4 seeds names from source, so only comptime-only names stay order-dependent. |
| 2 | Which unit a dependency-loop error message starts from. | Can differ. |
| 3 | The "referenced by" notes that go through a shared comptime call. | Can differ. |
| 4 | Branch quota of generic instances: a program that fails with "evaluation exceeded N backwards branches" on one thread because of declaration order can compile with N threads. | P4, not implemented yet. Until then the result can change from run to run. |
| 5 | Names of anonymous types: `a__struct_123` gets a hash suffix when N > 1. | P7, not implemented yet. Until then the numbers depend on order. |
| 6 | Order of tests and of global assembly blocks: sorted by source position when N > 1. | Sorted when the serial tail runs. Full sorting arrives with P4. |

## Debug flags

| Flag | Effect |
|---|---|
| `--debug-sema-order=default\|reverse\|shuffle:SEED` | Picks ready units in a different order. With one thread this is the P2 order-dependence test. |
| `--debug-defer-every=K` | Defers every K-th unit to the serial tail, to exercise the retry path. |
| `--debug-sema-stats` | Prints per-thread counts: units per kind, claims, waits, deferrals and idle time. |

## How it works, in short

- Every analysis unit is claimed before it runs. A thread that needs a unit
  another thread holds waits for it (`Zcu/SemaParallel.zig`, `waitFor`).
- A wait that would close a cycle, or a wait made while building a type, defers
  the unit instead. Deferred units run again on one thread after the workers
  finish (the serial tail), in source order.
- Types and file root types are published only when complete (P5). A thread
  that finds a type being built by another thread waits for it.

## Measuring

Measure with a ReleaseFast compiler. A Debug compiler records a stack trace for
every allocation behind one lock, which serializes all threads and hides any
speedup.
