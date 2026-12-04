# Upstream progress on parallel analysis and code generation

State on 2026-12-04. "Upstream" is `ziglang/zig` on Codeberg, master at `65d12cada4` (2026-12-04),
read from the local ref `upstream/master`. The fork's base is `7d78b5f` (2026-11-30).

How this was compiled: `git log upstream/master` (full history), the Codeberg issue and pull-request
API, the archived GitHub tracker, the ziglang.org devlog and release notes 0.13 to 0.17, and Ziggit.
Nothing was built or run. Every claim has a link or a commit hash. Section 5 lists what could not be
verified. Quotes are verbatim and short.

## 1. Upstream state

### 1.1 Short version

- Upstream analyzes on **one thread** and has no branch, pull request or issue that implements
  parallel semantic analysis. It is a stated goal since 2024 and still described as distant.
- Upstream's position (mlugg, 2026-04-27): parallel analysis needs **language changes first**, and
  a compiler-only implementation is "not desirable to upstream".
- Around that one thread, everything else is parallel: per-file AstGen, C objects and vendored
  libraries, N code generation threads for the self-hosted backends, one linker thread.
- The LLVM backend is the exception: one thread builds IR. Upstream's plan for it is N threads
  building IR into **one** module through a "linker" thread, not N modules.
- Upstream is removing its calls into the LLVM library (`zig_llvm.cpp` is to be deleted) and has
  opened an issue for its own optimizer. Splitting LLVM modules is explicitly not a priority, and
  for release builds it is rejected.
- Compile speed effort goes to incremental compilation and the self-hosted backends and linkers.
- Non-reproducible output is treated as a bug with milestone "Urgent", fixed by making the order
  of operations deterministic, with no flag.

### 1.2 What runs in parallel today

| Stage | Threads | Since | Source |
|---|---|---|---|
| Parse and AstGen, one task per file | all | long-standing | [Andrew Kelley, Ziggit, 2025-01-23](https://ziggit.dev/t/zig-build-not-using-all-the-cores/8111/3); [mlugg, 2026-07-28](https://mlugg.co.uk/posts/incremental-compilation-internals/) |
| C objects, libc and other vendored libraries, compiler-rt | all | long-standing | same Ziggit post; `Compilation.dispatchPrelinkWork` |
| Intern pool safe for N writers (per-thread lists, shards by thread id) | n/a | 2024-07-08 | GitHub PR [#20528](https://github.com/ziglang/zig/pull/20528), first commit `525f341f33` "Zcu: introduce `PerThread`"; follow-ups [#20593](https://github.com/ziglang/zig/pull/20593) |
| Code generation on a thread separate from analysis | 1 | 2024-07-16, shipped in 0.14.0 | GitHub PR #20632 (`65ced4a334`); [0.14.0 notes](https://ziglang.org/download/0.14.0/release-notes.html#Multithreaded-Backend-Support) |
| Code generation on N threads, linker on its own thread ("1 semantic analysis thread, N codegen threads, 1 linker thread") | N | 2025-06-12, shipped in 0.15 | GitHub PR [#24124](https://github.com/ziglang/zig/pull/24124) (`9eb400ef19`, `5bb5aaf932`); [devlog 2025-06-14](https://ziglang.org/devlog/2025/#2025-06-14); [0.15.1 notes](https://ziglang.org/download/0.15.1/release-notes.html#Threaded-Codegen) |
| The same for the SPIR-V backend | N | 2026-06-14 | `c6d178f93d`; [devlog 2026-06-26](https://ziglang.org/devlog/2026/#2026-06-26) |
| All of the above on `std.Io` instead of `std.Thread.Pool` | n/a | 2025-12-22 | Codeberg PR [#30557](https://codeberg.org/ziglang/zig/pulls/30557) (`18bc7e802f`) |
| Semantic analysis | **1** | | `src/Zcu.zig:351` "Only accessed from the Sema thread"; Andrew Kelley, same Ziggit post: "Only one thread at a time can work on semantic analysis" |
| LLVM backend: building IR | **1**, on the analysis thread | | `src/target.zig:995-1003`: "does not support N separate threads because they would all just be locking the same mutex to protect Builder" |
| LLVM: optimizing and emitting the object | **1** | | `src/zig_llvm.cpp`; [0.16.0 notes](https://ziglang.org/download/0.16.0/release-notes.html#Incremental-Compilation): "that step is entirely LLVM's responsibility" |
| Linking | **1** (self-hosted linkers); LLD uses its own threads | | [mlugg, 2026-07-28](https://mlugg.co.uk/posts/incremental-compilation-internals/): "our linker is entirely single-threaded" |

### 1.3 Groundwork that names parallel analysis as a reason

| Date | Change | What upstream said |
|---|---|---|
| 2024-06 | 0.13.0 roadmap | "Introduce Concurrency to semantic analysis to further increase compilation speed." ([notes](https://ziglang.org/download/0.13.0/release-notes.html#Roadmap)). The roadmaps of 0.14, 0.15, 0.16 and 0.17 no longer list it. |
| 2024-07-08 | Thread-safe intern pool, GitHub PR [#20528](https://github.com/ziglang/zig/pull/20528) | Jacob Young: "another step towards first putting codegen on a separate thread from sema and later making both sema and codegen multi-threaded." |
| 2025-01-05 | Branch quota, GitHub issue [#22410](https://github.com/ziglang/zig/issues/22410), **open**, milestone urgent | mlugg: "I consider status quo a bug, because it disallows parallelizing semantic analysis and would in theory require us to codify the exact analysis order into the language specification." The call site still carries the comment (`src/Sema.zig:7031-7033`). |
| 2026-03-10 | Type resolution rework, Codeberg PR [#31403](https://codeberg.org/ziglang/zig/pulls/31403) | mlugg: the old logic "is not compatible with incremental compilation or parallel semantic analysis, both of which are of course things we want to introduce". The dependency graph of analysis units became acyclic. |
| 2026-02-09, 2026-03-15 | Races between analysis and the backends: `b00ef1aea1`, `5d215838a7` (PR [#31525](https://codeberg.org/ziglang/zig/pulls/31525)) | Fixed by widening `Nav` so that a reader never sees a half-written state. |
| 2026-03-23 to 2026-09-29 | Fewer `Zcu.PerThread` parameters: `c0f3a23831`, PR [#36996](https://codeberg.org/ziglang/zig/pulls/36996) (`ebb8683ef1`), `1ecbc16172`; branch `less-pt-more-zcu` | Printing types and values no longer writes to the intern pool. |
| 2026-08-11 | `2a122576c3` "Sema: avoid using `InternPool.Index` in names" | Jacob Young: "These are not planned to ever be deterministic." Names now use `Zcu.anon_name_counter`, which only the analysis thread may touch. |
| standing | `src/Zcu.zig:88-91` | "Eventually, when we thread semantic analysis, we will want one of these per thread." |
| standing | `src/Zcu/PerThread.zig:67-69`, and PR [#30557](https://codeberg.org/ziglang/zig/pulls/30557) | Thread ids are "a temporary workaround"; "The eventual solution will likely involve significant changes to the `InternPool` implementation." The PR calls them "a slight hack" to "be replaced with something less janky in the future". |

### 1.4 In progress

| Topic | State | Source |
|---|---|---|
| LLVM backend on more than one thread | GitHub issue [#20635](https://github.com/ziglang/zig/issues/20635), open, urgent. `FuncGen` was split out of `Object` in PR [#31678](https://codeberg.org/ziglang/zig/pulls/31678) (2026-03-29) "so that LLVM code generation can happen on a separate thread to all `Object` interaction". [0.16.0 notes](https://ziglang.org/download/0.16.0/release-notes.html#LLVM-Backend): "multiple threads generating LLVM IR for different functions which then get glued together by a 'linker' thread". `ebce4c9f21` (2026-11-06) separates "the LLVM backend, which emits LLVM bitcode" from "the libllvm API calls". | links in cell |
| No more calls into the LLVM library | GitHub issues [#16270](https://github.com/ziglang/zig/issues/16270) and [#25492](https://github.com/ziglang/zig/issues/25492), open, urgent, on the 0.17 roadmap. Close criteria of #25492: "Delete `src/zig_llvm.cpp`, `src/zig_llvm.h`, and `src/codegen/llvm/bindings.zig`"; object files come from "invoking clang as a separate process". | links in cell |
| Reproducible output | Codeberg issues [#36946](https://codeberg.org/ziglang/zig/issues/36946) (link inputs queued in a timing-dependent order) and [#37696](https://codeberg.org/ziglang/zig/issues/37696) (`__anon_N` carries the thread id), both open, milestone Urgent. Landed: `0fe0d69c63` "Elf2: make binaries more reproducible" (mlugg: "these will be fixed, don't worry!"), `549c32e138`, `dd01fe96d3` (Dwarf2), `6418840f90` (Mach-O workaround, to be reverted when #36946 is fixed). | links in cell |
| Names without compiler-internal numbers | GitHub issue [#24116](https://github.com/ziglang/zig/issues/24116), open, urgent. mlugg: "We should aim to generate *descriptive* names." Still raw intern pool indices in `codegen/llvm.zig:3787`, `codegen/c.zig:8119`, `link/Elf/ZigObject.zig:1011`, `link/MachO/ZigObject.zig:699`. | links in cell |
| Incremental compilation | The main compile-speed investment. Four issues opened 2026-12-04: memoized comptime calls as tracked units ([#37869](https://codeberg.org/ziglang/zig/issues/37869): "associate each memoized call with an `AnalUnit`"), a fuzzer that checks "path independence" ([#37870](https://codeberg.org/ziglang/zig/issues/37870)), Mach-O and Windows linking (#37868, #37871). | links in cell |
| Thread scheduling in `std.Io.Threaded` | Issue [#30595](https://codeberg.org/ziglang/zig/issues/30595) (work stealing, open), branch `threadtheft` (WIP), PR #31664 (closed unmerged). | links in cell |
| One thread budget for a tree of processes | GitHub issue [#20274](https://github.com/ziglang/zig/issues/20274), open; branch `jobserver` with "std.job: add Robust Jobserver implementation" (mlugg, 2025-12-05, unmerged). | links in cell |
| Compiler on `std.Io.Evented` (fibers) | Works, with "a not-yet-diagnosed performance degradation" ([devlog 2026-02-13](https://ziglang.org/devlog/2026/#2026-02-13)). | link in cell |

### 1.5 Planned, no code yet

- **Parallel semantic analysis.** mlugg, [devlog 2025-06-14](https://ziglang.org/devlog/2025/#2025-06-14):
  "(in the more distant future) parallelizing semantic analysis". mlugg,
  [Ziggit 2026-04-27](https://ziggit.dev/t/bun-s-zig-fork-got-4x-faster-compilation-times/15183/19):
  "to implement this feature without an avalanche of bugs and inconsistencies, we need to make
  language changes" and "we are going to make these enhancements, but hacking them in for a flashy
  headline isn't a good outcome for our users."
- **An optimizer inside the compiler.** Codeberg issue [#37853](https://codeberg.org/ziglang/zig/issues/37853)
  (Andrew Kelley, 2026-12-02). Goal against LLVM: "Ability to optimize functions independently (on
  separate threads)."

### 1.6 Rejected, deprioritised or ruled out

| Topic | Decision | Source |
|---|---|---|
| Parallel analysis without settled language rules | Not wanted. Of Bun's fork: "The changes in this Zig fork are not desirable to upstream for several reasons." The reason given is results that depend on analysis order. | [mlugg, Ziggit, 2026-04-27](https://ziggit.dev/t/bun-s-zig-fork-got-4x-faster-compilation-times/15183/19) |
| Splitting LLVM output into modules, Debug | Not pursued: "There's nothing wrong with doing this for Debug builds in theory, but it's simply not the right place for us to focus our efforts." It "has a hard performance ceiling". | same post |
| Splitting LLVM output into modules, release | Rejected: "isn't appropriate for release builds because it hinders optimization." | [mlugg, 2026-04-28](https://ziggit.dev/t/bun-s-zig-fork-got-4x-faster-compilation-times/15183/28) |
| ThinLTO as the answer | Not preferred: "full LTO seems like the 'correct' way to do this". | [mlugg, 2026-04-28](https://ziggit.dev/t/bun-s-zig-fork-got-4x-faster-compilation-times/15183/30) |
| Parallelism in the LLVM backend in general | Lowest priority: it "will always be lowest priority on the list of things that would benefit from parallelism." | [Jacob Young, 2025-07-14](https://github.com/ziglang/zig/issues/20635#issuecomment-3069313177) |
| Intern pool indices as stable identifiers | Ruled out: "not planned to ever be deterministic." | `2a122576c3`, 2026-08-11 |
| LLM-written code, prose, bug reports or ideas | Not accepted: "No LLM-generated content, whether it be code or prose." Also: no paraphrasing, "No LLMs for finding bugs", no sharing of LLM brainstorming. | [Code of conduct](https://ziglang.org/code-of-conduct/#strict-no-llm-no-ai-policy) |

### 1.7 Upstream after the fork's base (`7d78b5f..upstream/master`, 239 commits)

Mostly build-system work. A trial merge (`git merge-tree --merge-base 7d78b5f parallel-sema
upstream/master`, run today) conflicts in `src/Compilation.zig` and `src/codegen/llvm/lib.zig`
only. Commits that touch what the fork changed:

| Commit | What | Effect on the fork |
|---|---|---|
| `8fee82026e` (2026-12-02) | The source and AST of every file without AstGen errors are freed after AstGen and loaded again on demand. | `File.getTree` and `File.getSource` write `file.tree` and `file.source` without a lock. Two callers are in analysis code (`src/Sema.zig`, the "not accessible outside function scope" errors) and run on workers. Found by reading, not reproduced. The window existed for files served from the ZIR cache; this commit widens it to all files. |
| `a4d7425e56` (2026-12-02) | Machine outliner skipped unless a function is `minsize`. | Source of the conflict in `codegen/llvm/lib.zig`; the split and thin paths set outliner options too. |
| `ae80368945` (2026-12-03) | `link.C` stores rendered code in fixed-size chunks; `flush` no longer reserves capacity up front. | Merges cleanly; the sorted C output (P11) sits in the rewritten code and needs its test re-run. |
| `917d88246e` (2026-12-01) | Cache digests memoized in the compiler and the maker. | Other source of the conflict in `Compilation.zig`. |
| `cc0d77bdf3`, `4135c83ef7`, `c37d733def` | Elf2: aarch64 support, relocation fixes. | Merge cleanly. `Elf2.canonicalize` assumes one architecture (gap 3.4). |

## 2. Mapping

Relations: **same** approach, **different** approach, **conflicts** with upstream's direction,
**not addressed** upstream, **adopt** (upstream has something to take).

| Fork piece | Upstream counterpart | Relation | Note |
|---|---|---|---|
| P1: flake, `SemaStats`, `ci/measure.sh` | `--time-report` (PR [#37849](https://codeberg.org/ziglang/zig/pulls/37849), 2026-12-03), Tracy zones (`9816568058`), `--debug-log zcu-stats`/`ip-stats` | different | Fork-only infrastructure. Where a number exists in `--time-report`, use that. |
| P2: `--debug-sema-order`, shuffle check | Issue [#37870](https://codeberg.org/ziglang/zig/issues/37870) (fuzzing for "path independence"); `6402e119e8` fixes the order as "function bodies first" | same goal, not addressed | Upstream has no order-shuffling test. Closest in spirit to something upstream wants. |
| P3: per-thread stack, progress node, timer; `beginUnit`/`endUnit` | `src/Zcu.zig:88-91` ("one of these per thread"); `analysis_in_progress` is still one global map (`src/Zcu.zig:243`) | same | The per-thread state is indexed by `PerThread.Id`, which upstream calls temporary. |
| P3: deferral and the serial tail | none | not addressed | Upstream's stated route is to remove order dependence in the language, so nothing needs a retry. |
| P4: error names seeded from ZIR | none. `GlobalErrorSet` is thread-safe (`c2316c5228`) but numbers by arrival. | not addressed, likely conflicts | Seeding makes code that is never analyzed change error integers and count toward `--error-limit`. The error name table is built from the whole global set (`src/codegen.zig:282`, `src/codegen/llvm.zig:458`), so seeded names that nothing uses also reach the output; the size effect was not measured. Upstream moved the other way in PR #31403: unused code has no effect. |
| P4: output sorted by source position (tests, assembly, exports, errors) | `src/Zcu.zig:5140`: "TODO: sort the dependency loops somehow to make the error bundle reproducible"; `computeAliveFiles` is ordered on purpose so it is "entirely consistent in a multi-threaded environment" (`src/Zcu/PerThread.zig:2630-2635`) | same | Same intent. `@compileLog` order differing from one thread is a language-visible change. |
| P4: branch quota retried after all callers | GitHub [#22410](https://github.com/ziglang/zig/issues/22410), open; `c14a630041` (2026-08-31) tracks the requested quota per memoized call | different | Upstream wants a new design of the quota itself, together with #21324. The fork's rule accepts programs one thread rejects. |
| P5: types and file roots published when complete; wait rule W1 | Same publish-then-fill pattern still upstream (`WipContainerType`). Upstream's fixes for readers: wider atomically written fields (`5d215838a7`). | not addressed | 48 hunks in `InternPool.zig`, the file upstream says will change significantly. |
| P6: `--sema-threads`, claims, waits, workers | none; planned after language changes (1.5) | not addressed | Workers start through `Io.Group.concurrent`, which matches PR #30557. Built on the post-#31403 acyclic graph, which answers the specific objection to Bun's fork. |
| P6: shared comptime calls; no memo hits in the tail | Issue [#37869](https://codeberg.org/ziglang/zig/issues/37869): each memoized call becomes its own `AnalUnit` | adopt | A memoized call as a unit can be claimed and waited for like any other unit. This replaces the fork's special cases. |
| P7: content-hash names for anonymous types and generic instances (`@typeName`) | GitHub [#24116](https://github.com/ziglang/zig/issues/24116): "descriptive names"; today a counter (`2a122576c3`) plus unqualified names (`4184767f7d`) | different | Upstream's counter works only with one analysis thread. A user proposed 16-digit hashes in #24116 (2025-07-05); no core reply. |
| P7: `__anon_<hash>`, `__lazy_<kind>_<hash>` in linkers and LLVM | Issue [#37696](https://codeberg.org/ziglang/zig/issues/37696), open, Urgent. `2a122576c3` switched Elf2, COFF and Wasm to map indices. | same problem, different | Map indices are stable only while arrival order is. The issue itself notes that masking the thread bits "probably isn't enough". |
| P7: `NameClashTable`, `--name-hash-seed` | none | not addressed | Exists only because names are hashes. |
| P8: `-fllvm-parts=N`, N `Object`s behind N mutexes | GitHub [#20635](https://github.com/ziglang/zig/issues/20635): N `FuncGen` threads, one `Builder` filled by the linker thread | different | Both remove the single `Builder` lock from the hot path. Upstream keeps one module. |
| P8: Debug, N modules compiled separately | 1.6: fine "in theory", not a priority | different, tolerated | The mode that fits upstream best: N bitcode files are also what N `clang` processes would take (#25492). |
| P8: release default, join then split for code generation (`ZigLLVMLinkParts`, `ZigLLVMTargetMachineEmitSplit`) | none | conflicts | 475 new lines in `zig_llvm.cpp`, the file #25492 deletes. Measured gain 1.1x. |
| `-fllvm-split=thin` (`ZigLLVMThinLink`) | 1.6: splitting rejected for release; full LTO preferred | conflicts | Also all C++ against the LLVM API. |
| `-flto=full\|thin` with parts | Upstream has `-flto=full\|thin` through LLD. With one part the fork writes what upstream writes. | same, extended | Thin modules with summaries handed to LLD fit the "bitcode out, external tool in" direction, while LLD stays. |
| P9: parallel incremental updates, threshold of 256 units | `updateZirRefs` was made single-threaded on purpose (`60318a1e39`). mlugg reports updates of the compiler itself under 0.4 s ([Ziggit, 2026-04-27](https://ziggit.dev/t/bun-s-zig-fork-got-4x-faster-compilation-times/15183/19)). | not addressed | The threshold keeps small updates on upstream's path. Upstream is changing these internals now (#37869, `203bbaee07`). |
| P10: done bits, stealing, shard counts | #30595, `threadtheft` | not addressed | Done bits and shards are keyed by thread id. |
| P11: `-freproducible`, sorted at flush | #36946, #37696, `0fe0d69c63`, #37870: always on, by a deterministic order of operations | different | Upstream treats any difference between runs as a bug, not an option. |
| P11: link inputs held and released in order (`link/Queue.zig`) | #36946 proposes exactly this: parallel producers, one task that forwards in a fixed order | same | Take upstream's fix when it lands and drop the fork's. |
| P11: `Elf2.canonicalize`, `sortSymtab`, `MappedFile.permuteChildren` | none; Elf2 gets determinism from arrival order | different | 891 lines in a file with 133 upstream commits since 2026-09-01. |
| Auto thread default (`-j` minus one, at most 8) | `-j` only; #20274 and branch `jobserver` for a shared budget; #37696 notes `zig build -j1` does not reach compile processes | not addressed, adopt later | The fork's gap 4.1 is the problem #20274 describes. |

## 3. Divergence risks

1. **Results depend on the host's core count.** `order_independent` is `threads > 1`
   (`src/Zcu/SemaParallel.zig:354`) and the default thread count is `min(8, cpus - 1)`
   (`src/main.zig`, `autoSemaThreads`). A machine with one or two logical CPUs gets stock names,
   stock error integers and the stock branch-quota rule; a machine with three or more gets the
   other set. The same source can compile on one and fail on the other, and `@typeName` strings
   differ between them. Upstream's objection to Bun's fork was exactly results that vary with
   analysis order; here they vary with the machine.
2. **Language-visible behaviour that upstream has not decided.** Hash names, the quota retry,
   seeded error integers and `@compileLog` order are answers to questions upstream intends to settle
   in the language (#22410, #24116). Whatever upstream picks, code written against the fork's
   answers may break.
3. **`zig_llvm.cpp` is scheduled for deletion** (#25492). The join-then-split release mode, the
   in-compiler thin link and the module sorting for reproducible LLVM output are the fork's 475 new
   C++ lines in that file (`ZigLLVMTargetMachineEmitSplit`, `ZigLLVMLinkParts`, `ZigLLVMThinLink`,
   `sortModule`).
4. **Thread ids are temporary upstream.** Per-thread state, done bits and the identity caches are
   indexed by `PerThread.Id`. An intern pool rework replaces P5 (48 hunks) and parts of P10.
5. **Two `threadlocal` variables** (`InternPool.wip_depth`, `SemaParallel.current_tid`) are not
   guarded by `build_options.io_mode`. Upstream guards its own (`src/Zcu/PerThread.zig:71-104`),
   because under `std.Io.Evented` a task that blocks can resume on another OS thread. Issue #1
   claims the design works in evented mode; with these two variables it does not.
6. **Elf2, Dwarf2 and `MappedFile` are being rewritten.** Since 2026-09-01: Elf2 133 commits
   (+17,697 −12,130), Dwarf2 52, `MappedFile` 13. The fork's Elf2 change is one 849-line block plus
   11 small hooks, so it merges, but it depends on node, symbol and section internals that change
   under it without a textual conflict.
7. **`llvm.Object` lifetime.** Upstream frees the `Object` before calling LLVM (`ebce4c9f21`) and
   supports several non-incremental updates in one process (`203bbaee07`). Gap 3.6 is this
   combination with N parts, untested.
8. **Memoized calls will become units** (#37869). That changes the unit count (seven kinds today),
   the claim table and the rule "no memo hits in the serial tail".
9. **A process-tree thread budget** (#20274) would replace `-j` arithmetic. A fixed "at most 8"
   default then double-counts.
10. **Lazy AST reload** (`8fee82026e`), see 1.7.
11. **Squashed history.** Every sync is a three-way merge with a hand-given base (gap 2.4), while
    upstream lands about 25 commits a week in the files the fork changes (341 since 2026-09-01).

## 4. Recommendations

Upstreaming is closed by policy, not by design: Zig accepts no LLM-written code, prose, bug reports
or ideas (1.6), and that covers a rewrite by hand of what is here. So "aligned" means three things:
merges stay cheap, programs behave as they will on upstream, and each piece can be deleted the day
upstream ships its own. In order:

1. **Merge upstream now, then weekly** (gaps 2.1, 2.2). Two conflicting files today. After the merge,
   put a lock around `File.getTree`/`getSource` or load before workers start (risk 10).
2. **Stop tying language behaviour to the thread count** (risk 1). Set `order_independent` from one
   build setting that does not look at `threads` or the CPU count, on by default, and keep
   `--sema-threads=1` as a thread count only. Keep one switch that restores stock behaviour for the
   comparison tests. This also settles gap 3.9.
3. **Guard or remove the two `threadlocal` variables** (risk 5), or correct the claim in issue #1.
4. **Freeze the LLVM C++.** Keep `-fllvm-parts` for Debug and `-flto` through LLD. Do not make
   `-fllvm-split=thin` or the join-then-split release mode a default (gaps 4.2, 4.3: default parts
   for Debug only). Add no further functions to `zig_llvm.cpp`. If release splitting stays, the
   route that survives #25492 is thin modules written as bitcode and linked by an external tool.
5. **Follow #20635 for IR building.** When upstream has N `FuncGen` threads feeding one `Builder`,
   drop the N-`Object` locking in `LlvmParts` and split at bitcode emission instead.
6. **Reproducibility: no user-facing switch in the long run.** Keep the C backend and LLVM sorting,
   which are small. Do not extend the Elf2 work (E6 dynamic) until upstream's Elf2 settles; the two
   ports already do without it. Replace the held link inputs with upstream's fix for #36946 when it
   lands, and the `__anon_` hashes with upstream's fix for #37696 if it is content-based.
7. **Treat hash names as provisional.** Keep `Identity` for what needs content (part choice, sort
   keys, linker symbols). Keep the `@typeName` format behind one function, so that it can change to
   whatever closes #24116, and tell users not to depend on it.
8. **Rework shared comptime calls onto units** once #37869 lands, and delete the memo special cases.
9. **Keep error-name seeding, and record what it costs.** It is the one change that lets code
   which is never analyzed alter results, and it puts unused names into the error name table.
   Measure the table size on a real program. Nothing upstream replaces it yet; revisit when
   upstream says how error integers are assigned under parallel analysis.
10. **Replace "at most 8" with a shared budget** when #20274 or the `jobserver` branch lands
    (gap 4.1). Until then pass the share down from the maker.
11. **Do not report fork findings upstream** (gap 3.8 says "reported upstream"). The policy excludes
    bug reports found with an LLM.

What upstream would say to each piece on technical grounds alone, policy aside:

| Piece | Likely answer | Why |
|---|---|---|
| Order shuffle test (P2) | closest to acceptable | A debug flag that proves order independence; same aim as #37870. |
| Per-thread progress node and timer (P3) | acceptable in shape | It is what the comment in `Zcu.zig` asks for. |
| Ordered link inputs (P11) | acceptable in shape | It is the fix sketched in #36946. |
| Content-based `__anon_` symbol names (P7) | open | #37696 needs something; upstream prefers descriptive names. |
| Claims, waits, deferral, serial tail (P3, P6) | rejected for now | Upstream wants the language order-independent first, so nothing is retried. |
| Quota retry (P4) | rejected | #22410 asks for a redesign of the quota, not a retry. |
| Error-name seeding (P4) | rejected | Unanalyzed code would affect the program. |
| Hash suffixes in `@typeName` (P7) | rejected | "descriptive names" (#24116). |
| `-fllvm-parts`, Debug | not merged | "not the right place for us to focus our efforts"; upstream plans one module built by N threads (#20635). |
| Release splitting, `-fllvm-split=thin` | rejected | "hinders optimization"; full LTO preferred. |
| `-freproducible` | rejected as a flag | Reproducibility is expected always. |
| Auto thread default | rejected | A second thread knob next to `-j`; #20274 is the planned answer. |

## 5. Not verified

- The content of the "Zig Roadmap 2026" stream (2025-07-03, [zig.show episode 41](https://zig.show/episodes/41/)).
  No transcript was read. Whether it mentions parallel analysis is unknown.
- Which language changes upstream means by "we need to make language changes". Only #22410 is tied
  to parallel analysis in upstream's own words; #24116 is related by subject. No proposal about error integer numbering, `@compileLog` order or
  test order was found.
- Whether upstream has a private or unpublished design for parallel analysis. No public branch has
  one (branches of `ziglang/zig` listed 2026-12-04).
- The GitHub project "compiler performance" (`orgs/ziglang/projects/2`), referenced by mlugg in
  GitHub issue #22236, was not opened.
- What replaces LTO once LLD is no longer a dependency.
- The race in 1.7 and risk 5 come from reading the code. Neither was reproduced.
- The "likely answer" column in section 4 is inference from the quoted statements, not something
  upstream said about this fork.
- Codeberg search is fuzzy and returns at most 50 results per query. 872 distinct issues and pull
  requests were screened by title and body; one about parallel analysis that uses none of the
  search terms could have been missed.

## 6. Sources

- Upstream history: `git log upstream/master`, hashes as cited.
- Codeberg `ziglang/zig`: issues 30595, 31380, 31555, 36517, 36946, 37696, 37853, 37869, 37870;
  pull requests 30557, 31403, 31525, 31678, 36996, 37425, 37454, 37624, 37849.
- GitHub `ziglang/zig` (archive): issues 16270, 20274, 20635, 21165, 22236, 22410, 24116, 25492;
  pull requests 20528, 20593, 20632, 24124.
- ziglang.org: devlog [2025](https://ziglang.org/devlog/2025/) and [2026](https://ziglang.org/devlog/2026/);
  release notes 0.13.0, 0.14.0, 0.15.1, 0.16.0, 0.17.0; [code of conduct](https://ziglang.org/code-of-conduct/).
- Ziggit: [topic 15183](https://ziggit.dev/t/bun-s-zig-fork-got-4x-faster-compilation-times/15183)
  posts 19, 28, 30 (mlugg); [topic 8111](https://ziggit.dev/t/zig-build-not-using-all-the-cores/8111/3) post 3 (Andrew Kelley).
- mlugg, ["Inside Zig's Incremental Compilation"](https://mlugg.co.uk/posts/incremental-compilation-internals/), 2026-07-28.
