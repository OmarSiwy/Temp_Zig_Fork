# 11. Testing, CI, and the upstream sync bot

## The idea: test order dependence without threads

Race bugs are hard to test because they need unlucky timing. The fork's main trick (issue #3, P2) is
to separate the two kinds of problem:

- **Order dependence** (chapter 4): results that change when units run in another order. You do not
  need threads to find these. One thread with a *different but fixed* order shows them every time, and
  the order can be replayed from a seed.
- **Races** (chapter 5): two threads touching shared data at once. These need real threads, many runs,
  and stress cases.

So the compiler got a debug flag that changes how the work queue picks the next unit:

```zig
// src/Zcu.zig:3530ff, findOutdatedToAnalyze
+    if (zcu.sema.config.order != .default) {
+        // `--debug-sema-order` (issue #3): pick among all ready units by the requested order.
+        if (SemaParallel.pickReady(zcu)) |unit| { ...return unit; }
+    }
```

```zig
// src/Zcu/SemaParallel.zig:857-862, pickReady
    const start: usize = switch (s.config.order) {
        // Functions first, as upstream: they feed codegen sooner.
        .default => 0,
        .reverse => total - 1,
        .shuffle => s.rng.random().uintLessThan(usize, total),
    };
```

`--debug-sema-order=shuffle:7` is deterministic: same seed, same order, same bug. It only shuffles the
choice of the next *root* unit; nested analysis is still depth-first, as it is with threads. Issue #3
lists its limit: it "cannot find thread bugs" such as half-built types or deadlocks.

Any order other than `default` also turns on `order_independent`, so the order tests check the fixes
of chapter 4, not stock behavior. The other debug flags:

| Flag | Purpose |
|---|---|
| `--debug-defer-every=K` | defers every K-th unit, to test that a retry in the serial tail leaves nothing behind |
| `--debug-sema-stats` | per-thread counters (chapter 1) |
| `--debug-parallel-update-min=N` | threshold for threads on later incremental updates |
| `--debug-reify-hash-collide` | Debug compilers: every reified type gets hash 0, to test `checkReified` |
| `--debug-llvm-name-clash` | gives two LLVM symbols one name, to test that it is an error and nothing is written |

## The test scripts

All print one `ok`, `FAIL` or `skip` line per check. `test/parallel_all.sh <zig> [reference-zig]` runs
them in order:

```sh
# test/parallel_all.sh
run sema_order "$root/test/sema_order/run.sh" "$zig" $ref
run sema_stats "$root/test/sema_stats.sh" "$zig"
run incremental_random "$root/test/incremental_random.sh" "$zig"
run llvm_parts "$root/test/llvm_parts/run.sh" "$zig"
run lto "$root/test/lto/run.sh" "$zig" $ref
run elf_repro "$root/test/elf_repro/run.sh" "$zig"
# macho_repro only with PARALLEL_ALL_MACHO=1
```

### `test/sema_order/run.sh`

For each example in `test/sema_order/*.zig`, the compiler's output (errors and `@compileLog` text,
with `line:column` removed) must be the same under 16 shuffled orders and 6 runs at 4 threads:

```sh
    results=$(
        for s in $(seq 1 16); do out "$zig" build-obj -fno-emit-bin ... --debug-sema-order=shuffle:$s "$f"; done
        for r in $(seq 1 6); do out "$zig" build-obj -fno-emit-bin ... -j4 --sema-threads=4 "$f"; done
    )
    n=$(echo "$results" | sort -u | wc -l)
    if [ "$n" -ne 1 ]; then
        echo "FAIL $name: $n different outputs"; fail=1
    elif "$zig" build-obj ... "$f" >/dev/null 2>&1 &&
        ! "$zig" build-obj ... --debug-sema-order=shuffle:1 "$f" >/dev/null 2>&1; then
        echo "FAIL $name: compiles with default settings, but not under another order"; fail=1
```

Walking `error_order.zig` (chapter 4) through the script:

1. 16 runs with `--debug-sema-order=shuffle:1` to `shuffle:16`, one thread each, and 6 runs with
   `-j4 --sema-threads=4`. Each run fails on purpose (`@compileLog` is a compile error) and prints the
   logged values. The script replaces every `line:column` with `L:C` and takes the md5 of the output.
2. `sort -u | wc -l` counts distinct outputs. The test passes only if all 22 runs agree, which with
   error-name seeding they must, since the numbers come from the source. If anything made the numbering
   depend on which unit ran first, some run would differ and the script would print
   `FAIL error_order.zig: 2 different outputs`.
3. The second check ("compiles with default settings, but not under another order") does not apply,
   because this file never compiles.
4. With a reference compiler, `ZIG_SEMA_THREADS=1` output must equal stock Zig's.

The second check came from commit `7a251085d8`: comparing orders only with each other misses a
mistake that every order makes (two different types merged under every order would pass). With a
reference compiler, the default output must also match stock Zig. The script sets
`ZIG_SEMA_THREADS=1`, so "default" means stock behavior.

The examples, each tied to a fix in chapter 4:

| File | Checks |
|---|---|
| `error_order.zig` | error integers and error-set order |
| `asm_order.zig` | global assembly order |
| `tests_order.zig` | test order |
| `quota.zig`, `quota_nested.zig` | branch quota retry, direct and through nested instances |
| `quota_fail_order.zig`, `quota_nested_fail_order.zig` | the same programs in the declaration order that the stock compiler rejects |
| `quota_plain_fn.zig` | the plain-function quota bug |
| `names.zig` | `@typeName` of anonymous types, instances, `anytype` instances |
| `typeof_alloc.zig` | allocations tracked inside dropped comptime AIR |
| `astgen_error.zig` | error seeding on a file with AstGen errors |
| `symbols.zig`, `deep_list.zig` | linker symbol names, deep identities |

Then it compares `nm` output of the self-hosted ELF linker across orders and requires hashed
`__anon_`/`__lazy_`/`__func_` names, and runs `check_reify` for each kind of reified type with the hash
forced to collide.

### The others

- `test/sema_stats.sh`: the stats counters print and are consistent (waits while work was ready ≤ all
  waits).
- `test/incremental_random.sh`: random edits, chapter 9.
- `test/llvm_parts/run.sh`: each program prints the same with 1, 2, 4 and 16 parts, threads or not, in
  Debug, ReleaseSafe, ReleaseFast; optimized IR is the same on every run with threads; "gate 4", a call
  across parts is still inlined in ReleaseFast (`inline_main.zig`); stripped Debug with 8 parts has one
  sha256 in 10 runs; and a name clash is an error with no output.
- `test/lto/run.sh`: every row of the LTO table in chapter 7; with a reference compiler, one-part
  outputs must match stock Zig byte for byte (ignoring `.comment` and the build id, `260c01a018`).
- `test/elf_repro/run.sh`: the TLS fix, and one sha256 across 8 threads and several single-thread
  orders for static, PIE, shared and dynamic outputs (the dynamic ones skip while `elf2_dynamic` is off).
- `ci/macho-repro.sh`: Mach-O builds, cross from Linux or native on macOS; `MACHO_REPRO_BREAK` appends
  a random byte to every output to check that the check can fail.

Unit tests in the compiler: `Pending.firstOf` (`src/Zcu/SemaParallel.zig`, end of file) and the
`MappedFile.permuteChildren` fuzz test against the obvious version.

## CI: `.github/workflows/validate.yml`

Runs on pushes to `parallel-sema*`, on pull requests, by hand, and when called by the sync bot:

1. Build the compiler with Nix exactly as users get it (`nix build .#from-source`).
2. Run a hello world three ways: default (threads on), `-fllvm-parts=4`, and `ZIG_SEMA_THREADS=1`.
3. Fetch the LLVM tools of the same LLVM version.
4. `LTO_SKIP_CROSS=1 test/parallel_all.sh result/bin/zig`. The Windows and WASI LTO links are skipped
   because the Windows LTO link fails with upstream Zig too (gap 3.8).

The workflow pins actions to commits and checks the Nix installer against a recorded sha256. It uses
no secrets. It runs only a release compiler, so the Debug-only checks (`checkReified`, the LLVM name
clash) never run in CI (gap 3.7).

`.github/workflows/macho-repro.yml` builds the compiler on Linux and runs `ci/macho-repro.sh` natively
on a macOS runner. It runs by hand only, because Mach-O output is not reproducible yet even from
upstream.

## The upstream sync bot: `.github/workflows/sync-upstream.yml`

Commit `c7579c8fc0`. Every 6 hours:

![Codeberg master is fetched and merged; a conflict opens an issue; a clean merge is pushed to sync/upstream and validated; a pass moves main and parallel-sema, a failure opens an issue](img/11-sync-bot.svg)

1. **merge**: fetch Codeberg master. If `main` already contains it, stop. Otherwise merge it into
   `main` in the runner. On a conflict, open (or comment on) an issue labelled `upstream-sync` listing
   the conflicting files, and stop. On success, force-push the merge to `sync/upstream`.
2. **validate**: call `validate.yml` on that merge commit.
3. **promote**: only if validation passed, fast-forward `main` and `parallel-sema` to it. If someone
   pushed meanwhile, the fast-forward fails and the next run tries again.
4. **report**: if validation failed, open or comment on an `upstream-sync` issue; `main` stays.

Two design choices are explained in its header: merging, not rebasing, so the fork's commits keep
their hashes and `flake.lock` files that pin them keep working; and running the tests inside this
workflow, because pushes made with `GITHUB_TOKEN` start no other workflows.

This branch, `sync/upstream`, is the first such merge, done by hand: merge commit `b42c8cba82`
("Merge remote-tracking branch 'upstream/master' into sync/upstream"), then two fixes the merge needed:
`817ebbbd29` (the lazy file lock of chapter 5, for upstream's `8fee82026e`) and `6a13f097f6` (the
flake's source list needed `doc/build` and `doc/build.html.in`, which upstream's `build.zig` now
reads; gap 2.5 proposes turning that allow-list into a deny-list).

## The flake

`flake.nix` gives `nix run`, `nix shell` and `nix profile install` for the compiler. If
`prebuilt.json` has an entry for this exact source and system, it downloads the archive from a GitHub
release; otherwise it builds from source (30 minutes or more, about 8 GB of memory, per
`doc/parallel-sema.md`). `ci/release.sh` builds and attaches an archive and records it in
`prebuilt.json`. Today there is one entry, for x86_64-linux, and gap 1.1 says it predates the
automatic thread count and the Dwarf2 fix, so it no longer matches the source and users build from
source. The flake also patches `/usr/bin/env` (used to detect the native ABI) to the Nix store path.
