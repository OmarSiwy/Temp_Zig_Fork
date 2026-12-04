# 12. What upstream does instead, and what remains

Sources: `doc/upstream-progress.md` (a research write-up of upstream's history, issues and statements,
dated 2026-12-04; it says nothing was built or run for it) and `doc/remaining-gaps.md`. Everything
below comes from those two files; the "likely answer" judgments are the research's inference, not
statements by upstream.

## Upstream's position

- **Analysis stays on one thread for now.** It has been a stated goal since 2024 (0.13.0 roadmap:
  "Introduce Concurrency to semantic analysis"), and much groundwork names it as the reason: the
  thread-safe InternPool (2024), the type resolution rework that made the unit dependency graph
  acyclic (PR #31403, 2026-03), and the branch-quota bug report #22410. But there is no branch or PR
  that implements it, and later roadmaps no longer list it.
- **Language changes first.** mlugg, 2026-04-27, about Bun's fork: "to implement this feature without
  an avalanche of bugs and inconsistencies, we need to make language changes", and "hacking them in for
  a flashy headline isn't a good outcome for our users". The concern is results that depend on
  analysis order, which is chapter 4 of these notes. Upstream's route is to remove order dependence in
  the language, so nothing needs retrying; the fork's route is to retry and sort.
- **LLVM.** Upstream's plan (GitHub #20635) is N threads building IR into **one** module, glued by a
  "linker" thread, not N modules. It is removing its C++ calls into LLVM (GitHub #25492: delete
  `zig_llvm.cpp`), and opened an issue for its own optimizer (Codeberg #37853). Splitting modules for
  Debug is "not the right place for us to focus our efforts"; for release it "isn't appropriate ...
  because it hinders optimization"; and "full LTO seems like the 'correct' way".
- **Reproducibility** is treated as a bug with milestone "Urgent" (Codeberg #36946, #37696), to be
  fixed by a deterministic order of operations, always, with no flag.
- **Upstreaming the fork is closed by policy**: Zig's code of conduct accepts no LLM-written code,
  prose, bug reports or ideas.

## The running example, the fork's way and upstream's way

| Question for `main.zig` | Fork today | Upstream's stated direction |
|---|---|---|
| Who analyzes `first` and `second`? | two threads, claims and waits (chapter 3) | one thread today; threads only after language changes |
| Name of `struct { x: u8 }` | `main.second__struct_<16 hex>` | a counter today; "descriptive names" wanted (#24116) |
| LLVM IR for `first` and `second` | two modules, one per part, joined or not at flush | several `FuncGen` threads feeding **one** module through a "linker" thread (#20635) |
| ReleaseFast optimization | one joined module, or ThinLTO-style parts | one module; splitting "hinders optimization" |
| Same bytes on every run | `-freproducible`, on by default where supported | always, by a deterministic order of operations, no flag |

## Piece by piece

Condensed from the mapping table in `doc/upstream-progress.md` section 2:

| Fork piece | Upstream | Relation |
|---|---|---|
| order shuffle test (P2) | #37870 wants a fuzzer for "path independence" | same goal |
| per-thread progress node and timer (P3) | upstream's own comment asks for it | same |
| claims, waits, deferral, serial tail | nothing | not addressed; upstream wants no retries |
| error-name seeding | `GlobalErrorSet` numbers by arrival | likely conflicts: unanalyzed code now affects results |
| sorted outputs | a TODO in `Zcu.zig` asks for sorted loop errors | same |
| branch quota retry | #22410 wants a quota redesign | different |
| content-hash names | #24116 wants "descriptive names" | different |
| `__anon_<hash>` in linkers | #37696 (thread id in `__anon_N`) | same problem, different fix |
| `-fllvm-parts` | #20635: one module, N `FuncGen` threads | different |
| release join-then-split, thin split | rejected for release | conflicts; all in `zig_llvm.cpp` |
| `-flto` with parts | upstream has `-flto=full\|thin` via LLD | extended |
| held link inputs | #36946 proposes the same | same |
| Elf2 canonical layout | Elf2 is deterministic by arrival order | different; Elf2 had 133 upstream commits since September |
| auto thread default | `-j` only; #20274 and a `jobserver` branch for a shared budget | not addressed |

## Divergence risks

From `doc/upstream-progress.md` section 3:

1. Results depending on the host's core count. **Fixed** by `9968b44fa6` (chapter 6).
2. Language-visible behavior that upstream has not decided (hash names, quota retry, seeded error
   integers, `@compileLog` order). Whatever upstream picks, code written against the fork's answers may
   break.
3. `zig_llvm.cpp` is scheduled for deletion, and the fork adds about 475 lines there.
4. Thread ids are "a temporary workaround" upstream; per-thread state, done bits and identity caches
   are indexed by them.
5. Two `threadlocal` variables (`wip_depth`, `current_tid`) are wrong under `std.Io.Evented`.
6. Elf2, Dwarf2 and `MappedFile` are being rewritten under the fork.
7. `llvm.Object` lifetime with several non-incremental updates and N parts is untested.
8. Memoized comptime calls will become units (Codeberg #37869), which would replace the fork's special
   cases (no memo hits in the serial tail, shared-call references).
9. A process-tree thread budget (#20274) would replace the "at most 8" default.
10. Lazy AST reload (`8fee82026e`). **Fixed** by `817ebbbd29` (chapter 5).
11. Squashed history: the fork's first commit imports upstream as one commit, so syncs need a
    hand-given merge base. The sync bot now merges, so future syncs are ordinary merges.

## What remains

Condensed from `doc/remaining-gaps.md`. Numbers are the file's.

**Shipping**

- 1.1 No release for the two ports; the master release predates the auto thread count and the Dwarf2
  fix.
- 1.2 Releases are built on one machine (8 GB, 25 min each, two killed for memory). Plan: upload from
  CI.
- 1.3 Only x86_64-linux has a prebuilt compiler.
- 1.4 The GitHub issues #1 to #12 still describe the plan, not the current state.

**Keeping up with upstream**

- 2.1 and 2.2 are what `sync/upstream` and the sync bot (chapter 11) address.
- 2.3 0.17.1 could follow upstream's `0.17.x` branch; d924 is frozen.
- 2.5 The flake's source list is an allow-list, so new upstream build inputs break it.
- 2.6 Upstream is moving under the fork (LLVM C++, Elf2, memoized calls). Plan: keep the C++ frozen,
  prefer upstream's builder threads when they land, stop extending Elf2 sorting.

**Correctness**

- 3.1 LLVM output is not reproducible with threads or parts (optimized IR and debug info order).
- 3.2 Mach-O: not reproducible even with one thread; weak exports break with several parts.
- 3.3 ELF dynamic reproducibility is written but never run with its switch on.
- 3.4 Review findings not fixed: an `errdefer wip.cancel` that stays armed after finish
  (`Zcu/PerThread.zig`); an explicit `-freproducible` with one thread and one part bypasses the
  switches; `incremental_debug_state` written without a lock; `last_initialized` covers one
  architecture.
- 3.5 d924 names one anonymous constant one lower than stock with one thread.
- 3.6 Untested: a second non-incremental update in one process with LLVM on the ports.
- 3.7 CI runs only a release compiler, so the Debug-only checks never run there.
- 3.8 The Windows LTO link fails, also upstream.
- 3.9 Whether to keep the three builtin behavior changes.
- 3.10 The two `threadlocal`s under evented I/O.
- 3.11 and 3.12 are done (chapters 6 and 5).

**Performance**

- 4.1 Oversubscription under `zig build`.
- 4.2 `-fllvm-parts` defaults to 1 though Debug gains 4.2x; awaiting a decision.
- 4.3 ReleaseFast: 1.1x with the default split, 3.9x with the thin split, whose effect on the produced
  program's speed is not measured.
- 4.4 Analysis stops scaling past 8 threads; the remaining contention changes of issue #11 (per-thread
  ready lists with stealing, spare workers, per-thread error lists, arenas) wait on measurements from a
  quiet machine (`ci/measure-waits.sh`, never run by its author).
- 4.5 Numbers reported by a user project are not yet explained.

## The research's recommendations, in its order

1. Merge upstream now, then regularly (done: this branch and the bot).
2. Stop tying language behavior to the thread count (done: chapter 6).
3. Guard or remove the two `threadlocal`s.
4. Freeze the LLVM C++; keep `-fllvm-parts` for Debug and `-flto` through LLD; do not make the release
   splits a default.
5. Follow upstream's #20635 for IR building when it lands.
6. Reproducibility without a user-facing switch in the long run; do not extend Elf2 dynamic work yet.
7. Treat hash names as provisional; keep the `@typeName` format behind one function.
8. Move shared comptime calls onto units once #37869 lands.
9. Keep error-name seeding, but measure what it costs (unused names reach the error name table).
10. Replace "at most 8" with a shared budget when one exists.
11. Do not report fork findings upstream (policy).
