# Remaining gaps

State on 2026-12-04. Branches: `parallel-sema` (upstream master 7d78b5f), `parallel-sema-0.17.1`,
`parallel-sema-0.18-d924f83bf`. Each item names what is missing, why it matters, and what closes it.
Upstream's own direction is collected in [upstream-progress.md](upstream-progress.md). In short:
upstream has no parallel Sema and wants language changes before it (mlugg, 2026-04); it treats
reproducible output as a bug to fix by ordering, without a flag (Codeberg #36946, #37696); and
upstreaming this fork is closed by its policy on LLM-written code.

## 1. Shipping (blocks users)

| # | Gap | Done when |
|---|---|---|
| 1.1 | No release for the two ports; the `parallel-sema` release predates auto threads and the Dwarf2 fix, so its `prebuilt.json` no longer matches and users build from source. | `validate` is green on all three branches, `ci/release.sh` run for each, `prebuilt.json` pushed, tags `0.17.1-parallel-sema`, `0.18.0-dev.349-parallel-sema`, `master-7d78b5f-parallel-sema`. VerA told. |
| 1.2 | Releases are built on this machine (8 GB, 25 min each; two were killed for memory). | `validate` uploads the `nix build` output it already made, and a `release` job (on tag push, `contents: write`) attaches it. The Nix store path is the same on any x86_64-linux machine, so the hash in `prebuilt.json` stays valid. |
| 1.3 | Only x86_64-linux has a prebuilt compiler. | aarch64-linux (`ubuntu-24.04-arm` runner) and aarch64-macos (macOS runner, or cross from Linux as macho-repro.yml does) added to the release job. |
| 1.4 | The fork's GitHub issues (#1–#12) do not record this session: auto threads, the ports, the Dwarf2 fix, the two locks, the measurements, CI. | Each issue gets a status comment; #1 links this file. |

## 2. Keeping up with upstream

| # | Gap | Done when |
|---|---|---|
| 2.1 | `parallel-sema` is 239 commits behind Codeberg master (2026-12-04). A trial merge conflicts in `src/Compilation.zig` and `src/codegen/llvm/lib.zig` only. | Merged, with `7d78b5f` as the explicit base (the fork's history is a squashed import, so git needs `--merge-base`), and `validate` green. |
| 2.2 | Nothing keeps it current. | A scheduled workflow (daily): fetch Codeberg master, merge with the last synced upstream commit as base (recorded in a file, e.g. `UPSTREAM`), push to `parallel-sema-sync` when clean, which runs `validate`; open an issue with the conflicting files when not. A person (or an agent) merges `parallel-sema-sync` into `parallel-sema` after a green run. Needs `contents: write` and `issues: write` for that workflow only. |
| 2.3 | The ports are frozen on one upstream commit each. | 0.17.1: follow upstream's `0.17.x` branch for point releases the same way. d924f83bf: frozen by design (it is VerA's pin); retire it when VerA moves. |
| 2.5 | The flake's source is an allow-list (`sourceFor` in flake.nix), so a new build input upstream breaks the build until it is added: the first sync needed `doc/build` and `doc/build.html.in`. | Turn it into a deny-list (everything except `doc/*.md`, `ci/`, `.github/`, `prebuilt.json`), so only real build inputs change the source hash. |
| 2.6 | Upstream is moving under the fork: `zig_llvm.cpp` is to be deleted (GitHub #25492), where the fork adds ~475 lines (split, thin link, sorting); upstream's LLVM plan is N `FuncGen` threads feeding one `Builder` (GitHub #20635, Codeberg PR #31678), not N modules; Elf2 had 133 upstream commits since September against the fork's ~890 added lines; Codeberg #37869 will make memoized comptime calls their own `AnalUnit`. | Each lands in a sync: keep the LLVM C++ frozen and small, prefer upstream's builder threads once they land (keep parts for Debug and `-flto` through LLD), stop extending Elf2 sort-at-flush, and replace the fork's memoized-call special cases when #37869 lands. |
| 2.4 | The squashed import makes every sync a hand-specified 3-way merge. | Optional: re-import with upstream history (graft 7d78b5f) so plain `git merge upstream/master` works. Rewrites history of a pushed branch, so only with agreement. |

## 3. Correctness

| # | Gap | Done when |
|---|---|---|
| 3.1 | Fixed 2026-12-05 for builds without debug info: with several LLVM parts, struct types are literal types, the debug lists have unique keys, every lazy `align` is set from the finished program before a part is written, and an off-by-one in `std.zig.llvm.Builder` (the first alignment forward reference read as "no alignment") is fixed. `test/llvm_parts` checks the joined IR, optimized IR and the executable in every split and LTO mode, six runs each, and -j1 = -j9. With debug information, see 3.13. | Done for stripped output. |
| 3.2 | Mach-O: output differs between runs even with one thread (upstream records a randomly named directory), and with several parts a weak export defined in one part is undefined at link time, so Mach-O is forced to one part. | macho-repro.yml green; `llvmPartCount` no longer special-cases Mach-O. |
| 3.3 | ELF dynamic reproducibility (E6) is written but has never run with its switch on; the ports have no Elf2 reproducibility at all (their Elf2 is too different). | `reproducible_enabled.elf2_dynamic = true` and `test/elf_repro` green on `parallel-sema`; ports documented as `-ofmt=c` only. |
| 3.4 | Unfixed review findings: `errdefer wip.cancel` stays armed after finish (`Zcu/PerThread.zig`); an explicit `-freproducible` with one thread and one part bypasses the switches; `zcu.incremental_debug_state` is written without a lock (`--debug-incremental` with threads); `last_initialized` covers one architecture. | Each fixed or closed with a reason. |
| 3.5 | `parallel-sema-0.18-d924f83bf` with one thread names some anonymous constants one lower than stock (`__anon_2202` vs `__anon_2203`): one intern happens elsewhere. Code is identical. | Found and made identical, or documented as accepted. |
| 3.6 | Untested: a second non-incremental update in one process (`--listen`, `zig build --watch` without `-fincremental`) with LLVM, on the ports, where the LLVM parts are freed after the first flush. | A test that runs two updates over `--listen`. |
| 3.7 | CI runs a release compiler only, so the reify checks and the LLVM name-clash check (C2) never run. | A `validate` job that builds a Debug compiler with debug extensions (no LLVM where possible) and runs those checks. |
| 3.8 | The Windows LTO link fails, also with upstream; skipped in CI. | Fixed here. Reporting upstream is not an option: Zig's code of conduct bans LLM-written code, reports and prose, so this fork stays a fork. |
| 3.10 | `InternPool.wip_depth` and `SemaParallel.current_tid` are `threadlocal`, which is wrong under `std.Io.Evented`, where tasks move between threads (found by reading, not reproduced). | Both carried in the per-thread state that `tid` selects, or a check that refuses analysis threads with an evented `Io`. |
| 3.11 | Fixed 2026-12-04: the order-independent rules followed "more than one thread", and the automatic count is one on a host with one or two CPUs, so the same source could compile on one host and fail on another. They now follow "thread count not set explicitly". | Done (all three branches). |
| 3.12 | Fixed 2026-12-04 on `sync/upstream`: upstream 8fee82026e unloads every file's source and AST after AstGen and reloads them lazily; two Sema error paths do that from analysis threads. Loading is now under `Zcu.lazy_file_mutex`. | Done; ports unaffected (they keep the AST). |
| 3.13 | Debug information with several analysis threads is not the same on every run: a reified type that several generic instances share (`std.meta.FieldEnum` of two structs with the same field names) is named after whichever instance created it first. The name shows in debug info and in `@typeName`. | A deterministic name for such types under the order-independent rules (for example the smallest instance name, or the generic function plus a content hash); then the debug-info checks in `test/llvm_parts/run.sh` stop skipping. |
| 3.9 | Auto threads changes three builtins' output (`@typeName` of anonymous types, `@compileLog` order, `@errorFromInt` at comptime). | Decide whether to keep, or make `@typeName` counters stable without hashes (per-parent counters in source order) so the default matches stock. |

## 4. Performance

| # | Gap | Done when |
|---|---|---|
| 4.1 | Auto threads oversubscribe under `zig build`, which already runs many compiles at once (VerA: 38 module roots × up to 8 threads). | The maker gives each compile a share of `-j` (or a job-token pool shared by all compiles), so the total stays near the core count. |
| 4.2 | `-fllvm-parts` defaults to 1, although Debug builds gain 4.2× (Zig compiler: 67 s → 16 s) and lose nothing. | Default of 8 (or `-j`) parts in Debug, 1 otherwise; README updated. Awaiting a decision. |
| 4.3 | ReleaseFast gains only 1.1× with the default split (one optimizer run on the joined module); `-fllvm-split=thin` gains 3.9× but inlines less across parts. | Run time of the produced program measured for both (the Zig compiler and a VerA benchmark); then pick a default or document the trade. |
| 4.4 | Analysis stops scaling past 8 threads (3.5× at 8, 2.5 s at 16). P10's remaining changes (2, 3, 5, 6) wait on measurements. | `ci/measure-waits.sh` on a quiet machine; act on whichever of claim waits, idle time or locks dominates. |
| 4.5 | VerA's numbers not yet explained: +25 ms on small incremental updates, ~60 s cold build-runner compile, fork default ~5% slower than its pinned compiler (likely LLVM 23.1.5 vs 23.1.2 and snapshot differences). | Re-measured on the d924 branch, which removes the snapshot difference. |
