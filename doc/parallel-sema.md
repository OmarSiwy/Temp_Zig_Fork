# Parallel semantic analysis

`zig build-exe --sema-threads=N ...` analyzes with N threads. The default is
`-j` minus one, at most 8, and `zig build`'s own compiles use it too. `--sema-threads=1`
runs exactly the upstream code path. The plan and the reasons behind each
choice are in the fork's issues #1 to #12.

This branch (`parallel-sema-0.18-d924f83bf`) is the same work on the older upstream snapshot
0.18.0-dev.349 (d924f83bf); its compiler reports `0.18.0-dev.349+parallel-sema` when built with the
flake. It differs from `parallel-sema` in these points:

- The split of the LLVM backend into `Object.flush` (bitcode) and `codegen/llvm/lib.zig` (libllvm),
  which `-fllvm-parts` builds on, is a backport of upstream ebce4c9f21.
- `-freproducible` for the new ELF linker is not ported: this snapshot's linker is too different
  from the one `Elf2.canonicalize` was written for. Asking for it there with threads is an error, and
  `test/elf_repro/run.sh` skips those checks.
- The incremental test cases use this snapshot's runner syntax (`#exe`, no comments), and
  `test/incremental_random.sh` runs its generated cases through `zig build test-incremental`.

## Getting the compiler

Each branch is one upstream Zig version with these changes applied. Pick the one your code is
written for; nothing in your source has to change.

| Upstream Zig | Branch | Flake reference |
|---|---|---|
| 0.17.1 (release) | `parallel-sema-0.17.1` | `github:OmarSiwy/Temp_Zig_Fork/parallel-sema-0.17.1` |
| 0.18.0-dev.349+d924f83bf | `parallel-sema-0.18-d924f83bf` | `github:OmarSiwy/Temp_Zig_Fork/parallel-sema-0.18-d924f83bf` |
| master at 7d78b5f | `parallel-sema` | `github:OmarSiwy/Temp_Zig_Fork/parallel-sema` |

With [Nix](https://nixos.org) and flakes enabled, on x86_64 Linux (here for 0.17.1):

```sh
nix run github:OmarSiwy/Temp_Zig_Fork/parallel-sema-0.17.1 -- build-exe main.zig   # run it once
nix shell github:OmarSiwy/Temp_Zig_Fork/parallel-sema-0.17.1                       # `zig` in this shell
nix profile install github:OmarSiwy/Temp_Zig_Fork/parallel-sema-0.17.1             # install it
```

In another flake:

```nix
inputs.zig-parallel.url = "github:OmarSiwy/Temp_Zig_Fork/parallel-sema-0.17.1";
# then, for example in a dev shell:
packages = [ inputs.zig-parallel.packages.${system}.default ];
```

The released archive is linked against libraries in the Nix store, so without Nix, build the branch
from source with CMake, as for upstream Zig.

Do not let the input follow your own nixpkgs: the released compiler is linked against the libraries of
the one pinned here.

If the source has a release, this downloads the compiler from GitHub. Otherwise Nix says so and builds
it, which takes 30 minutes or more and about 8 GB of memory. To make a release for the current commit,
run `ci/release.sh` on a machine of that system, then commit and push `prebuilt.json`.

## When it runs in parallel

N threads are used only when all of these hold. Otherwise the compiler prints
nothing and analyzes on one thread:

- `-j` gives at least 3 threads (one stays with the linker).
- On a later incremental update, at least `--debug-parallel-update-min` units are outdated.
- With the LLVM backend, `-fllvm-parts` is above 1 and allowed (see "Other flags"). Each part has its
  own IR builder, so threads do not queue for one.
- The backend generates code on its own thread, or there is no output file
  (`-fno-emit-bin`).

## Allowed differences from a one-thread build

With N > 1, results are the same as with one thread: same exit status and the
same error messages. The exceptions are the six below. Each of them already
depends on analysis order in upstream Zig, where moving a declaration within
a file can change it.

| # | Difference | Status in this branch |
|---|---|---|
| 1 | Error integers and error-set order, for error names that exist only at comptime (for example built with `@field`, or written only as `anyerror.Foo`). | Every other error name is interned from ZIR before analysis, files sorted by path (P4). One effect: `@errorFromInt` at comptime accepts the integer of any error name in the program's files, not only of names analyzed so far, so a program that one thread rejects with "integer value '3' represents no error" can compile. |
| 2 | Which unit a dependency-loop error message starts from, compared with one thread. | Fixed across N > 1 runs: loops start at their first unit in source order. |
| 3 | The "referenced by" notes that go through a shared comptime call. | Can differ. |
| 4 | Branch quota of generic instances: a program that fails with "evaluation exceeded N backwards branches" on one thread because of declaration order compiles with N threads. | A quota failure in a generic instance is retried after all callers, with quotas raised along instance-to-instance calls (P4). |
| 5 | Names of anonymous types and generic instances get a 16-digit content hash instead of a counter: `f__struct_2` becomes `f__struct_0274335d958f92ac`, `id__func_0` becomes `id__func_<hash>`. | Done (P7), also for the names the self-hosted linkers make up: `__anon_<hash>` and `__lazy_<kind>_<hash>`. LLVM duplicate numbering still uses arrival order. |
| 6 | Order of tests, global assembly, exports, and codegen, type and export errors: sorted by source position when N > 1. Errors and `@compileLog` lines that instances of one function report from the same position are in the order in which the instances are first referenced in the source. One thread prints the same lines in the order in which its work queue yields the instances, which can be another one. | Done (P4). |

The same rules apply to `--debug-sema-order=shuffle:SEED` with one thread, which is how they are
tested: `test/sema_order/run.sh <zig> [reference-zig]` checks each example under 16 shuffled
orders and 6 runs with 4 threads.

## Debug flags

| Flag | Effect |
|---|---|
| `--debug-sema-order=default\|reverse\|shuffle:SEED` | Picks ready units in a different order. With one thread this is the P2 order-dependence test. |
| `--debug-defer-every=K` | Defers every K-th unit to the serial tail, to exercise the retry path. |
| `--debug-sema-stats` | Prints per-thread counts: units per kind, claims, waits, deferrals, idle time, done-bit hits and lock wait times. |
| `--debug-parallel-update-min=N` | Later incremental updates use threads only if at least N units are outdated (default 256). |
| `--debug-reify-hash-collide` | Debug compilers only. Gives all reified types the same hash, to test the check for merged types (`checkReified` in `src/Sema.zig`). |
| `--debug-llvm-name-clash` | Compilers with debug extensions only. With `-fllvm-parts` above 1, gives two LLVM symbols one name while the parts are flushed, to test that this is an error and that no output is written. |

## Other flags

| Flag | Effect |
|---|---|
| `-freproducible`, `-fno-reproducible` | Sort output at flush so every run writes the same bytes. Default: on where output would otherwise depend on thread timing (`--sema-threads` above 1, or `-fllvm-parts` above 1, which has that effect with one analysis thread too), the build is not incremental, and the output path supports it. That is `-ofmt=c` so far. The LLVM backend through LLD or the old Mach-O linker is written and switched off until it has been tested (`reproducible_enabled` in `src/Zcu/SemaParallel.zig`); the new ELF linker is not covered on this branch. Asking for it elsewhere is an error. |
| `--name-hash-seed=N` | Changes the hashes in made-up names (difference 5). Only needed if the compiler reports that two different things got the same name. In later incremental updates it appends `_g<update>` to the new name instead of reporting. |
| `-fllvm-parts=N` | LLVM: build N modules in parallel (at most 16). Debug compiles each to its own object file. ReleaseFast and ReleaseSafe join them, optimize the whole program as one module, then generate machine code in N parts in parallel. Executables and dynamic libraries only; not with `-femit-asm`, ReleaseSmall, `-fincremental`, fuzzing, `-fopt-bisect-limit` or a GPU target. A program with module-level assembly is joined and compiled as one module. Default 1. |
| `-fllvm-split=codegen\|thin` | Where `-fllvm-parts` cuts the program in release modes. See "LTO and splitting". |

## LTO and splitting

Status: this section says what the code is written to do. As of the commits that added it
(branch `ps/finish`), none of it has been compiled or run; `test/lto/run.sh` is the check.

`-fllvm-split` is what Zig does to its own code. `-flto` is what the linker does to everything,
Zig, C and C++ alike, and needs LLD (ELF, COFF, Wasm; not Mach-O). `-flto` selects the LLVM
backend; `-flto -fno-llvm` is an error.

With `-fllvm-parts=1` every mode is what upstream does. With N parts:

| `-flto` | Debug | ReleaseFast, ReleaseSafe | Files the linker gets |
|---|---|---|---|
| none, `-fllvm-split=codegen` (default) | each part compiled on its own, in parallel | parts joined, optimized as one module, machine code generated in N parts in parallel | N objects |
| none, `-fllvm-split=thin` | as above: at O0 nothing is optimized across functions | each part is a thin module; the compiler runs the thin link itself, then imports, optimizes and generates code for the parts in parallel, on at most `-j` threads | N objects |
| `full` | parts joined; LLD optimizes | parts joined, full pre-link pipeline; LLD optimizes on one thread | 1 bitcode file |
| `thin` | each part is a thin module (O0 pre-link, with a summary); LLD runs ThinLTO | each part is a thin module; LLD imports between the Zig parts and the C and C++ objects, then optimizes and generates code in parallel, on at most `-j` threads | N bitcode files |

`-fllvm-split=thin` and `-flto=thin` are one mechanism run in two places: the same parts, the
same summaries, the same LLVM code. With `-flto=thin` the linker runs it over everything it is
given. With `-fllvm-split=thin` the compiler runs it over the Zig parts only and writes object
files, so it works with every linker, Mach-O included. A program with module-level assembly, and
a build with `-femit-llvm-ir`, `-femit-llvm-bc` or `--time-report`, falls back to
`-fllvm-split=codegen`. What stays visible after the thin link is what the program exports;
everything else the parts share is hidden and is dropped or made internal where nothing needs it.

`-flto=thin` with one part writes what upstream writes: bitcode without a summary, which LLD
treats as a full-LTO module, so Zig and C code are optimized apart. Real ThinLTO for Zig code
needs `-fllvm-parts` above 1. A program with module-level assembly, and a build with
`-femit-llvm-ir` or `-femit-llvm-bc`, is joined into one such module.

Analysis threads (`--sema-threads`) are usable in every row, because there are N IR builders
whatever happens to the modules afterwards. `-flto=full -fllvm-split=thin` is an error, and so is
`-flto=thin -fllvm-split=codegen` with more than one part.

`test/lto/run.sh <zig> [reference-zig]` checks every row.

Environment variables for test harnesses: `ZIG_SEMA_THREADS=N` sets the default of `--sema-threads`
(`ZIG_SEMA_THREADS=1` turns threads off everywhere, including under `zig build`),
and raises the default `-j` to at least N + 1. `ZIG_LLVM_PARTS=N` and `ZIG_LLVM_SPLIT=codegen|thin` set the defaults of `-fllvm-parts` and `-fllvm-split`. `ZIG_SEMA_PARALLEL_UPDATE_MIN=N` sets the default of
`--debug-parallel-update-min`.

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
