# Handoff: parallel semantic analysis and parallel LLVM

Branch `parallel-sema` of `OmarSiwy/Temp_Zig_Fork`. Base: upstream Zig `7d78b5f` (0.18.0-dev,
2026-11-30). The plan is in issues #1 (tracking) and #2 to #12 (P1 to P11); `file:line`
references in the issues are against upstream `7d78b5f`. The user doc is
`doc/parallel-sema.md`.

This file says exactly what is done, what was verified and how, what was not verified, the
known issues with a reproduction for each, and the next steps per proposal.

## 1. State at a glance

Branch `ps/finish` (`025fd74f..ps/finish`) adds steps L0 to L5, E0 to E2, E4, E5, G1, A1 to A3
and F0 of `plan-lto-and-leftovers.md`. It was written under a rule of no builds: every changed Zig
file passes `zig ast-check` and `zig fmt --check`, which is parsing, not type checking; the shell
scripts pass `sh -n`; `src/zig_llvm.cpp` and the workflow file were checked by nothing. Not done:
E6 (inventory only, section 6) and C2 (not started: `NameClashTable` keys its owners by
`InternPool.Index`, a nav is not one, and it was not established that a clash recorded during
flush would be reported instead of ignored). `test/parallel_all.sh <zig> [reference-zig]` runs
every check.

| Proposal | Issue | State | Verified here |
|---|---|---|---|
| P1 baseline, flake, measurements | #2 | Done | Builds; `ci/measure.sh` not run (needs 8+ cores) |
| P2 order shuffle | #3 | Done | Yes |
| P3 per-thread state, deferral | #4 | Done | Yes |
| P4 order-independent results | #5 | Done | Yes (`test/sema_order`) |
| P5 publish when complete | #6 | Done | Yes |
| P6 claims, workers, serial tail | #7 | Done; 2 races fixed after first commit | Yes (self-analysis at 4 threads, stress loops) |
| P7 content-hash names | #8 | Done in the frontend and C backend; linker names not done | Yes for frontend names |
| P8 parallel LLVM | #9 | Codegen split, N builders, full and thin LTO with parts, `-fllvm-split=thin` written (`ps/finish`); gates not run | Nothing: the Zig side parses (`zig ast-check`), the C++ was checked by no tool, none of it was compiled or run |
| P9 parallel incremental | #10 | Done | `test-incremental` native cases pass with threads |
| P10 contention | #11 | Changes 1 and 4 plus counters done; 2, 3, 5, 6 wait on measurements | Yes for correctness; no scaling numbers |
| P11 reproducible output | #12 | Flag, sort key, C backend done. Written and switched off (`reproducible_enabled`): LLVM parts sorted, new ELF linker for static executables with `linksection` sections and held link inputs. Dynamic ELF: inventory only (section 6). MachO2: not started | C output as before. The rest: nothing, never compiled or run |

Commits on top of upstream, oldest first:

```
fc08a690 Import upstream Zig at 7d78b5f            (on main)
ccd3c3f7 P1: flake.nix, analysis counters and measurement script
6e2b7079 P2, P3, P5, P6: parallel semantic analysis behind --sema-threads
6dfa595b P6 fix: claim units that are checked but not outdated
1903562b P4, P7: order-independent results and content-hash names
b351e057 P6 fix: lost writes when another thread grows an intern-pool list
16c258bc P9, P10, P11 (first parts)
<this>   P8 (codegen split), doc, HANDOFF.md
```

## 2. The machine this was built on, and why there are no speed numbers

The container reports 2 CPUs but delivers one core of throughput: two CPU-bound processes take
1.44 s where one takes 0.77 s. Every timing here is therefore meaningless for scaling. On top
of that:

- A **Debug** compiler is useless for timing parallel analysis. Its `SafeAllocator` captures a
  stack trace on every allocation behind one lock (`src/main.zig:160`), which serializes all
  threads. Always measure with a **ReleaseFast compiler built with LLVM**
  (`nix build .#from-source`, or cmake with `-DCMAKE_BUILD_TYPE=Release`).
- A ReleaseFast compiler built *without* LLVM (x86 backend) barely optimizes: compiler
  self-analysis took 240 s (upstream) and 235 s (fork, 1 thread) here.

Numbers that do hold: one thread costs nothing (235 s vs 240 s upstream, same machine, same
build mode), and the fork's one-thread output equals upstream's on every example.

## 3. Build and run locally

```sh
git clone -b parallel-sema https://github.com/OmarSiwy/Temp_Zig_Fork && cd Temp_Zig_Fork

# Without LLVM, from the C bootstrap (the flake's `bootstrap` package):
nix build .#bootstrap          # result/bin/zig
# With LLVM 23 (needed for P8 and for meaningful timings):
nix build .#from-source
# Or with an existing Zig 0.18-dev that can build this tree:
zig build -p stage3 -Dno-lib -Denable-llvm=false            # Debug, fast to build
zig build -p stage3-rf -Doptimize=ReleaseFast -Denable-llvm  # for timings
```

Workload used for all self-analysis checks (the compiler analyzing itself, no codegen):

```sh
# build_options for src/main.zig: copy the generated one once.
zig build -Dno-lib -Denable-llvm=false            # creates .zig-cache/o/*/options.zig
cp "$(ls -t .zig-cache/o/*/options.zig | head -1)" /tmp/opts.zig

ZIG=./stage3/bin/zig
$ZIG build-exe -fno-emit-bin -fno-llvm -fno-lld -j9 --sema-threads=8 --debug-sema-stats \
    --zig-lib-dir lib --dep build_options -Mroot=src/main.zig -Mbuild_options=/tmp/opts.zig
```

Expected: exit 0, `deferrals 0`, about 184k claims, about 15.7M `done_fast`.

## 4. Tests: what to run, and what each result means

Run these in this order on the local machine. Items marked **not yet run** must be run before
anything is merged anywhere.

1. **Order tests** (seconds):
   `test/sema_order/run.sh ./stage3/bin/zig <upstream-zig>`. Every line must be `ok`. Each of
   the 8 examples must give one output across 16 shuffles and 6 runs at 4 threads, and the
   default output must equal upstream's.
2. **Stress loops for the two fixed races** (minutes). Expect 0 panics:
   ```sh
   for i in $(seq 200); do ./stage3/bin/zig build-obj -fno-emit-bin --zig-lib-dir lib \
     -j9 --sema-threads=8 test/sema_order/names.zig 2>&1 | grep -q panic && echo PANIC; done
   # same with test/sema_order/quota_fail_order.zig
   ```
3. **Incremental with threads** (~20 min). Use the flake's skip flags, otherwise LLVM, CBE and
   libc cases fail for environment reasons:
   ```sh
   ZIG_SEMA_THREADS=8 ZIG_SEMA_PARALLEL_UPDATE_MIN=1 zig build test-incremental \
     -Denable-llvm=false -Dskip-non-native -Dskip-release -Dskip-libc -Dskip-llvm -Dskip-cbe
   ```
   Here, without skip flags, threaded and serial runs gave the identical set: 93 pass, the same
   182 fail (environment). With skip flags it must be all-pass, as upstream.
4. **Behavior and compile-error tests with threads** (**not yet run**; upstream takes 51 and
   39 min single-threaded on the 2-core box). Same skip flags, `ZIG_SEMA_THREADS=8`. The
   upstream baseline here already had 3 failing behavior steps (environment); compare against
   an unthreaded run of the same command, not against zero.
5. **`nix flake check`** (**not yet run**): fmt, behavior, errors, incremental, single-threaded.
6. **Reproducible C output** (seconds): build any program with `-ofmt=c -j9 --sema-threads=8
   -freproducible` 10 times and compare `sha256sum`. Currently differs, see 5.2.
7. **P8** (**not yet run**; needs LLVM). See section 6, P8, in order.

## 5. Known issues, each with a reproduction

### 5.1 Rare spurious "missing struct field" (possibly already fixed)

Seen once in about 30 runs, before commit `b351e057`:

```
lib/std/Io/File/Writer.zig:69:21: error: missing struct field: flush
        .vtable = &.{
```

Command: `zig build-obj -ofmt=c -j4 --sema-threads=4 -freproducible hello.zig`, where hello.zig
uses `std.fmt.bufPrint`, `std.ArrayList` and `std.mem.sort`. It means a struct's default field
values were read as missing. The lost-write race fixed in `b351e057` (writes into an
intern-pool list another thread was growing) can produce exactly this, so it is probably the
same bug. It was not seen in the 9 runs of that build after the fix (plus 80 runs of another file), which is not proof. Action: run
the hello.zig loop 500 times at `--sema-threads=8`. If it appears again, check
`ensureStructDefaultsResolved` (`src/Sema/type_resolution.zig`) for a read of default values
that does not go through `beginUnit`.

### 5.2 AIR of some functions depends on analysis order (L2 not met yet)

With `-ofmt=c -freproducible`, single-threaded `--debug-sema-order=shuffle:1` and `shuffle:2`
give C files that differ only in temporary numbers (`t31` vs `t8`) inside a few functions.
Loop labels had the same cause and are now numbered in emission order (`src/codegen/c.zig`,
`loopId`). The emitted code is otherwise identical, so this is about AIR instruction indices,
not semantics. Something emits one more (dead or debug) AIR instruction under one order than
under the other. Candidates, in order: memoized comptime calls (`Sema.zig`, `memoized_call`,
around line 7221), lazy layout or `@sizeOf` paths, inferred error sets resolved before or after
the caller.

How to find it:

```sh
zig build-obj -ofmt=c --debug-sema-order=shuffle:1 -freproducible -femit-bin=a.c hello.zig
zig build-obj -ofmt=c --debug-sema-order=shuffle:2 -freproducible -femit-bin=b.c hello.zig
diff a.c b.c | head        # gives the function, e.g. Io_Condition_waitUncancelable__<hash>
zig build-obj ... --verbose-air shuffle:1 / shuffle:2      # Debug compiler; diff that function
```

This blocks L2 (same machine code per function) for any backend, and L3 for the C backend.

### 5.3 Upstream x86 backend drops global assembly

`test/sema_order/asm_order.zig` built with the self-hosted ELF backend has no `.mysec`, also
in upstream. Not caused by this work. The C backend emits it in source order.

### 5.4 Two races found and fixed. Their pattern may exist elsewhere

1. `6dfa595b`: a unit that is checked but not outdated (lazily reached, such as
   `memoized_state`) was analyzed with no claim, so a second thread read half-written state.
   Now every checked unit is claimed.
2. `b351e057`: `setCapacity` in `InternPool.zig` copied a list's elements before taking its
   mutex, and Nav writers took the wrong mutex. The rule is now: any thread that writes an
   element of another thread's intern-pool list in place must hold that list's
   `mutate.<list>.mutex`, and growth copies under that mutex. **Audit every other in-place
   cross-thread write against this rule**: `grep -n "getLocal(.*tid).mutate" src/InternPool.zig`.

## 6. Next steps, per proposal, in priority order

### P8 (issue #9): parallel LLVM

What is written:

- `src/zig_llvm.cpp`, `ZigLLVMTargetMachineEmitSplit`: runs `ZigLLVMTargetMachineEmitToFile`
  without an object output (optimization plus `-femit-llvm-ir`/`-bc`), then
  `llvm::splitCodeGen` into N files with a target-machine factory. Declared in `src/zig_llvm.h`,
  bound in `src/codegen/llvm/lib/bindings.zig` (`emitSplit`).
- `src/codegen/llvm/lib.zig`: `EmitOptions.bin_parts`; with more than one part it calls
  `emitSplit`.
- `src/Compilation.zig`: `llvmPartCount` (the rules from the issue's table) and
  `<obj>.partK.o` paths; each part is sent to the linker as `load_object`.
- `src/main.zig`: `-fllvm-parts=N`, `-fllvm-split=codegen` (`thin` is a clear error for now).
- The Zig side type-checks with `have_llvm = true` (the trick: copy `/tmp/opts.zig`, set
  `have_llvm: bool = true`, run the self-analysis command with `-lc`; exit 0).

Steps:

1. **Compile the C++** against LLVM 23: `nix build .#from-source`. If `splitCodeGen` or
   `createTargetMachine` changed signature, first fix `ci/llvm_split_check.cpp`, which uses
   the same calls standalone:
   ```sh
   clang++ -std=c++17 $(llvm-config --cxxflags) ci/llvm_split_check.cpp -o /tmp/split \
     $(llvm-config --ldflags --libs) && /tmp/split ci/llvm_split_input.ll && nm /tmp/part*.o
   ```
   Expect `sum`, `other` and `main` spread over three objects and `add` promoted to a hidden
   external.
2. **Gate 4 (inlining)**: the `a.zig`/`b.zig` example in the issue with `-OReleaseFast
   -fllvm-parts=8 -femit-llvm-ir`: the optimized IR of `sum` must contain no `call`. It
   should pass by construction, since the split comes after optimization.
3. **Correctness**: run the behavior tests with LLVM at `-fllvm-parts=4` for Debug and
   ReleaseFast. There is no flag in the test harness yet. Add `ZIG_LLVM_PARTS` the same way as
   `ZIG_SEMA_THREADS` (`src/main.zig`, look for `environ_map.get("ZIG_SEMA_THREADS")`).
4. **Gate 5 table** (wall, CPU sum, slowest part, peak RSS, debug-info size at N = 1, 4, 8,
   16) on an 8+ core machine. Post it in issue #9.
5. **Gates 2 and 3** (same machine code share; benchmarks within 1%). Only then call the
   release split "recommended" in the doc.
6. **N IR builders**: written, **never compiled** (the machine had no room for another build). Rules
   and locking are in the header of `src/Zcu/LlvmParts.zig`. `Object.isShared()` marks every place in
   `src/codegen/llvm.zig` that differs from one module. Debug compiles each part to its own object
   (`Compilation.flushLlvmParts`); the release modes and programs with module-level assembly are joined
   first (`ZigLLVMLinkParts`). With parts above 1, LLVM has the `separate_thread` feature, which is what
   lets `semaWorkerCount` use analysis threads. Run `test/llvm_parts/run.sh <zig>`, then the behavior
   tests with `ZIG_LLVM_PARTS=4 ZIG_SEMA_THREADS=4`.
   Known gap: if two `@extern` calls name one symbol with different types, their placeholders have the
   same name, so `Object.declareForeignNavs` cannot order them by content. Arrival order decides whose
   type and attributes the LLVM declaration gets, in Debug and in release modes.
7. **`-fllvm-split=thin`**: ThinLTO pre-link pipeline with summaries in `zig_llvm.cpp`; LLD
   path for ELF, COFF and Wasm; `ThinLTOCodeGenerator` for Mach-O.

### P11 (issue #12): byte-identical output

Done: `-freproducible`, `link.SortKey`, `Zcu.SemaParallel.reproducibleSupported` (only `.c`),
the C backend's sorted declarations, and identity-based names. An explicit `-freproducible`
on any other format is a fatal error that names the issue.

Steps:

1. Fix 5.2 (the AIR difference). Without it no backend reaches L3.
2. **New ELF linker** (`src/link/Elf2.zig`): written but never compiled or run, and off in
   `reproducibleSupported`. `canonicalize` runs before addresses are assigned: it trims leaf
   nodes, sorts the GOT and the children of every node (`MappedFile.permuteChildren`), packs the
   file (`MappedFile.compact`) and reassigns segment addresses. `sortSymtab` rewrites `.symtab`
   and `.strtab` after the last `idle`. To try it, return true for `.elf` in
   `reproducibleSupported` and link a static, stripped executable. The comment on that function
   lists the tables which still follow arrival order.
3. **P7 linker names**: `__anon_<index>` (`Elf2.zig:8657`) and `__lazy_<kind>_<index>`
   (`:5789`) become `Identity.ofValue` hex. Same in the other linkers.
4. **LLVM**: sort functions and globals by key in `Object.flush` before writing bitcode, and
   make duplicate-global numbering identity-ordered (`lib/std/zig/llvm/Builder.zig:10468`).
5. **Mach-O** (`src/link/MachO2.zig`): inventory first, as the issue says.

#### E6, dynamic linking in the new ELF linker: the inventory, and why no code was written

Step E6 of the plan was to sort `.dynsym`, the PLT and `.rela.dyn` the way `sortSymtab` sorts
`.symtab`: as a last edit of finished bytes. The tables were listed first, from `src/link/Elf2.zig`.
Lines are from the tree at the E0 commit. "Not read" means the code was seen in a search, not read.

| Table | What stores an index or offset into it | Depends on history, not only on order |
|---|---|---|
| `.dynsym` | `Symbol.Global.dynsym_index` of the owner, of its alias, and of the unversioned alias of a versioned global (`updateGlobalDynamic`, `deleteOwnedDynsym`); the keys of `versioned_dynsym_owners`; `info.sym` of every `.rela.dyn` and `.rela.plt` entry (`relaUpdateSym`, driven by `changed_symtab_index`); `.gnu.version`, a parallel array; the buckets and chains of `.hash` | No: a deleted entry is replaced by the last one, so the count is exact |
| `.dynstr` | `st_name` of every dynamic symbol; the keys of `elf.needed` (`DT_NEEDED`), `elf.dynamic.soname` and `elf.dynamic.rpath` (`flushDynamic`). `elf.verdef` and `elf.verneed`: not read | Probably: `deleteOwnedDynsym`, as far as it was read, removes no name |
| `.hash` | nothing outside it | Yes: `ensureDynsymHashCapacity` doubles `nbucket` when half the symbol count exceeds it and never lowers it, so `nbucket`, and the size, follow the highest count ever reached |
| `.gnu.version_d`, `.gnu.version_r` | not read | not read |
| `.plt`, `.plt.sec`, `.got.plt`, `.rela.plt` | one number, `PltEntry`: the index in `elf.plt`, in `.rela.plt` (`fromRela`), and the slot of the other three (`PltEntry.targetAddr`; the loops that write the entries, around line 14750, not read) | Yes: a PLT entry that is no longer needed stays as a free `.rela.plt` entry and is reused (`ensurePltEntry`), so the count is the highest ever reached |
| `.rela.dyn` | `Reloc.rela_index`, the values of `elf.got`, `copied_globals[...].rela_index` | Yes: a deleted entry stays inside `sh_size` as `R_*_NONE`, with the free list's next index in `r_offset` and its length in `r_addend` (`relaDeleteOne`) |

Leaf nodes: `trimLeafNodes` trims declarations, FDEs, merge sections, `.symtab`, `.got` and the
section header table. The nodes of the tables above keep the size they grew to, which should move
everything behind them in their segment; that follows from how nodes are laid out and was not
tested.

What this means. The plan treats E6 as three permutations. Four of the rows above are not
permutations: their sizes or contents record what was added and removed on the way, which happens
whenever a symbol is first seen in a shared object and later defined locally. Sorting finished
bytes cannot make those files equal. They need compaction, with every index in the first column
rewritten in memory, inside `canonicalize`, before addresses are assigned. That is larger than the
plan's estimate and touches code that was not read, so nothing was written, and
`reproducibleSupported` rejects everything dynamic from this linker, a static PIE included.

### P10 (issue #11): contention

Done: change 1 (`DoneBits`, lock-free finished bit with a Debug twin check), change 4 (at
least 64 shards, `InternPool.min_shards`), and counters `done_fast`, `graph_lock_ns` and
`side_lock_ns` in `--debug-sema-stats`. Change 5, for dependencies and references only
(`SemaParallel.Pending`, applied in `endUnit`): written, not yet compiled or run. Still one side
lock each: `unitFailed`, `addInlineReferenceFrame`, `resetUnit` and the mark functions.

Next: on an 8+ core machine, with a ReleaseFast LLVM-built compiler, run the self-analysis
command at N = 1, 2, 4, 8 with `--debug-sema-stats` and post the table in issue #11. Then do
changes 2 (per-thread ready lists with stealing), 3 (spare workers), 5 (per-thread error lists
replacing `side_mutex`) and 6 (per-thread arenas), **only those whose trigger fires**, one per
commit, re-running section 4 items 1 to 3 after each. Today's suspects from the 1-core run:
`claim_wait_ns` (15 s summed over 4 threads), `graph_lock_ns` (9.6 s) and `side_lock_ns`
(3.1 s). The graph lock (`claim_mutex`) is taken by every queue call. A lock-free "already
wanted" check in `Zcu.ensure*AnalysisQueued` is the cheapest first fix.

### P9 (issue #10): remaining

Done: workers on later updates (gate `parallel_update_min`), namespace scan-once
(`SemaParallel.beginScan`/`endScan`), env vars, buffering `addDependency` per unit
(`SemaParallel.Pending`, shared with P10 change 5; not yet compiled or run). Not done: the five
stress tests in the issue (wide invalidation, type/value pair, namespace
race, random edits). Write those as `test/incremental` cases and run them with
`ZIG_SEMA_PARALLEL_UPDATE_MIN=1`.

### P7 (issue #8): remaining

Linker names (`link.uavName`, `link.lazyName`) and `NameClashTable` are written but not yet
compiled or run; `test/sema_order/run.sh` covers the names. The C and LLVM backends do not claim
their names in the table. The table in `Zcu/Identity.zig`'s header
comment is the specification. Adding a new non-exhaustive index type to the intern pool will
fail to compile in `Identity.hashAny` on purpose: map it to an identity, or whitelist it if
it is a plain value, as `VectorIndex` is.

## 7. Where things are

| Path | What |
|---|---|
| `src/Zcu/SemaParallel.zig` | Config, per-thread state, claims (`beginUnit`, `waitFor`, `endUnit`), `DoneBits`, workers, serial tail, sort keys, quota edges, namespace scan-once |
| `src/Zcu/Identity.zig` | P7 content identities |
| `src/Zcu/PerThread.zig` | `semaWorkerCount`, main loop, `runUnit`, `seedErrorNames`, the 7 `ensure*UpToDate` |
| `src/Sema.zig` | `TypeHasher`, `instanceIdentity`, `setTypeName` naming context, quota deferral (`emitBackwardBranch`) |
| `src/InternPool.zig` | P5 wait-for-complete types, `NameSuffix`, `min_shards`, `setCapacity` locking |
| `src/codegen/c.zig`, `c/type.zig`, `src/link/C.zig` | `IdSuffix`, `loopId`, sorted declarations |
| `src/zig_llvm.cpp`, `src/codegen/llvm/lib.zig`, `src/Compilation.zig` (`llvmPartCount`) | P8 |
| `test/sema_order/` | Order-independence examples and `run.sh` |
| `ci/measure.sh` | P1 measurements (8+ cores) |
| `ci/llvm_split_check.cpp`, `ci/llvm_split_input.ll` | P8 C++ API check |
| `doc/parallel-sema.md` | User doc: when threads are used, the six allowed differences, flags |

## 8. Rules to keep (from the plan and the skill)

- One thread (`--sema-threads=1`, default order) must stay byte-identical to upstream. Every
  new behaviour is gated on `zcu.sema.order_independent`, `zcu.sema.active` or
  `zcu.sema.reproducible()`. Check with the 12-example comparison and `test/sema_order/run.sh`
  with a reference compiler.
- A thread building a type never blocks (rule W1); it defers.
- Lock order: graph (`claim_mutex`), then side, then the Debug-only `outdated_lock`. Intern-pool
  list mutexes are leaves.
- Measure only with a ReleaseFast LLVM-built compiler on 8+ cores, minimum of several runs.
- `zig fmt --check src/` before every commit.
