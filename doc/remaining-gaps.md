# Remaining gaps

State on 2026-12-04. Branches: `parallel-sema` (upstream master 7d78b5f), `parallel-sema-0.17.1`,
`parallel-sema-0.18-d924f83bf`. Each item names what is missing, why it matters, and what closes it.
Upstream's own direction is collected in [upstream-progress.md](upstream-progress.md) and may change
the order below.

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
| 2.4 | The squashed import makes every sync a hand-specified 3-way merge. | Optional: re-import with upstream history (graft 7d78b5f) so plain `git merge upstream/master` works. Rewrites history of a pushed branch, so only with agreement. |

## 3. Correctness

| # | Gap | Done when |
|---|---|---|
| 3.1 | LLVM output is not reproducible with threads or parts: optimized IR differs between runs, and debug info order differs (`reproducible_enabled.llvm = false`; tests skip). | IR emitted in a sorted order per part and debug-info lists sorted; the two `llvm_parts` checks pass, then the switch goes on. |
| 3.2 | Mach-O: output differs between runs even with one thread (upstream records a randomly named directory), and with several parts a weak export defined in one part is undefined at link time, so Mach-O is forced to one part. | macho-repro.yml green; `llvmPartCount` no longer special-cases Mach-O. |
| 3.3 | ELF dynamic reproducibility (E6) is written but has never run with its switch on; the ports have no Elf2 reproducibility at all (their Elf2 is too different). | `reproducible_enabled.elf2_dynamic = true` and `test/elf_repro` green on `parallel-sema`; ports documented as `-ofmt=c` only. |
| 3.4 | Unfixed review findings: `errdefer wip.cancel` stays armed after finish (`Zcu/PerThread.zig`); an explicit `-freproducible` with one thread and one part bypasses the switches; `zcu.incremental_debug_state` is written without a lock (`--debug-incremental` with threads); `last_initialized` covers one architecture. | Each fixed or closed with a reason. |
| 3.5 | `parallel-sema-0.18-d924f83bf` with one thread names some anonymous constants one lower than stock (`__anon_2202` vs `__anon_2203`): one intern happens elsewhere. Code is identical. | Found and made identical, or documented as accepted. |
| 3.6 | Untested: a second non-incremental update in one process (`--listen`, `zig build --watch` without `-fincremental`) with LLVM, on the ports, where the LLVM parts are freed after the first flush. | A test that runs two updates over `--listen`. |
| 3.7 | CI runs a release compiler only, so the reify checks and the LLVM name-clash check (C2) never run. | A `validate` job that builds a Debug compiler with debug extensions (no LLVM where possible) and runs those checks. |
| 3.8 | The Windows LTO link fails, also with upstream; skipped in CI. | Reported upstream, or fixed. |
| 3.9 | Auto threads changes three builtins' output (`@typeName` of anonymous types, `@compileLog` order, `@errorFromInt` at comptime). | Decide whether to keep, or make `@typeName` counters stable without hashes (per-parent counters in source order) so the default matches stock. |

## 4. Performance

| # | Gap | Done when |
|---|---|---|
| 4.1 | Auto threads oversubscribe under `zig build`, which already runs many compiles at once (VerA: 38 module roots × up to 8 threads). | The maker gives each compile a share of `-j` (or a job-token pool shared by all compiles), so the total stays near the core count. |
| 4.2 | `-fllvm-parts` defaults to 1, although Debug builds gain 4.2× (Zig compiler: 67 s → 16 s) and lose nothing. | Default of 8 (or `-j`) parts in Debug, 1 otherwise; README updated. Awaiting a decision. |
| 4.3 | ReleaseFast gains only 1.1× with the default split (one optimizer run on the joined module); `-fllvm-split=thin` gains 3.9× but inlines less across parts. | Run time of the produced program measured for both (the Zig compiler and a VerA benchmark); then pick a default or document the trade. |
| 4.4 | Analysis stops scaling past 8 threads (3.5× at 8, 2.5 s at 16). P10's remaining changes (2, 3, 5, 6) wait on measurements. | `ci/measure-waits.sh` on a quiet machine; act on whichever of claim waits, idle time or locks dominates. |
| 4.5 | VerA's numbers not yet explained: +25 ms on small incremental updates, ~60 s cold build-runner compile, fork default ~5% slower than its pinned compiler (likely LLVM 23.1.5 vs 23.1.2 and snapshot differences). | Re-measured on the d924 branch, which removes the snapshot difference. |
