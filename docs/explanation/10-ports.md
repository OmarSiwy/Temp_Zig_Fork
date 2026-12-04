# 10. The ports to 0.17.1 and 0.18.0-dev.349+d924f83bf

## The idea

The fork was written against upstream master at `7d78b5f` (2026-11-30). People with code written for
a released Zig cannot use a master compiler, because the language and standard library change between
versions. So the same changes were applied to two other upstream versions. `doc/parallel-sema.md`
lists the branches:

| Upstream Zig | Branch | LLVM |
|---|---|---|
| 0.17.1 (release) | `parallel-sema-0.17.1` | 22 |
| 0.18.0-dev.349+d924f83bf | `parallel-sema-0.18-d924f83bf` | (the snapshot's own) |
| master | `parallel-sema` (and `sync/upstream`, this branch) | 23 |

`doc/remaining-gaps.md` 2.3 says the d924 branch is "frozen by design (it is VerA's pin)", meaning a
user project pins that snapshot.

Each port was made the same way: `git diff 7d78b5f parallel-sema -- src` applied to the target
version, then conflicts resolved by hand. The commit messages list what differed. Nothing in this
chapter's branches is in `git diff upstream/master HEAD`; it is from `git log` of those branches.

## Step 0 on both: backport the LLVM emit split

The fork's LLVM parts are built on an upstream change, `ebce4c9f21` ("llvm: refactor `llvm.Object.emit`
to free `llvm.Object` before LLVM emit"). After it, `Object.flush` returns bitcode, and
`codegen/llvm/lib.zig` loads and emits it. That split is what lets the fork produce bitcode per part
and run LLVM afterwards. Both older versions predate it, so each port starts with a backport:

- 0.17.1: `5b499000d7`
- d924: `ee73228cbb`

Both kept their version's `--verbose-llvm-ir`/`--verbose-llvm-bc` handling inside `flush`, and their
own target machine arguments.

## What differed

From `98b7515ac6` (0.17.1) and `649340358a` (d924):

| Difference | Master | 0.17.1 and d924 | What the port did |
|---|---|---|---|
| Resetting state between updates | `Zcu.reset` before each non-incremental update | no `Zcu.reset`; the ZCU state is created once | `SemaParallel.State.init` and `reproducible_resolved` go into `Zcu.init`/`initAfterCompilation`; `LlvmParts.init` replaces the single `LlvmObject.create` in `Compilation.create` |
| Packed types | `bitpack` names (`type_struct_bitpack_*`, `.@"bitpack"`) | `packed` names | renamed in the fork's code |
| Debug output of LLVM IR | log scopes, `-ofmt=llvmir/llvmbc` | `--verbose-llvm-ir/-bc` | kept the old flags; `llvmPartCount` is 1 with them, since they print one module |
| Misc API names | | `isRISCV`, `target_util.zigBackend`, `std.fmt.allocPrint`, managed argv lists | adapted |
| New ELF linker | the fork's canonical layout | an Elf2 "too different" to port | left out; only the content-hash names were ported |
| `Dwarf2.resetNodeRelocs` | exists | absent | dropped (`53ec3d48ee` on d924) |
| `zcuFileRootTypeReady` | exists | absent | dropped |

0.17.1 also kept its own `workaroundPrivateSymbolBugs` in `lowerNav`.

The consequence of leaving out the ELF layout: on both ports `reproducible_enabled.elf2_static` is
false, so `-freproducible` with threads works only for `-ofmt=c` there (`doc/remaining-gaps.md` 3.3:
"ports documented as `-ofmt=c` only").

## LLVM 22 on 0.17.1

`ec25e50032`: everything in `zig_llvm.cpp`/`.h` compiled against LLVM 22.1.8 as is, with one change.
0.17.1 turns loop vectorization off in `ZigLLVMTargetMachineEmitToFile` (LLVM issue 186922). The fork's
`ZigLLVMThinLink`, written against master, set `conf.PTO.LoopVectorization = true`. On 0.17.1 it stays
off, to match.

## Tests

Each version's test runner has a different manifest syntax for incremental cases:

- 0.17.1 (`7ded474ebf`): `#exe`, `#todo` for the description, `#update {name#}`, no `#require`.
  `tools/gen_incremental_random_edits.py` writes that syntax, and `test/incremental_random.sh` runs
  `test/src/Runner.zig`.
- d924 (`d7afdbee0a`): `#exe`, `#update { name #}`, no comment blocks (so descriptions are dropped),
  and the runner only works under the build system, so `test/incremental_random.sh` goes through
  `zig build test-incremental`.

Left out on both: `test/elf_repro`'s reproducibility checks (they skip themselves), and the TLSGD case
in `test/link/linux.zig` (0.17.1's Elf2 does not have that bug in that form; d924 already counts both
GOT entries and has no `test/link/linux.zig`). `test/sema_order`, `test/llvm_parts`, `test/lto`,
`test/sema_stats.sh` and `test/parallel_all.sh` are unchanged on d924. 0.17.1 also left out the
Mach-O CI scripts, whose pinned archives are master's LLVM 23 builds.

## Fixes made on master, carried over

Each branch got the later master fixes as separate commits: the two side-lock guards (`0eb56b9c23`,
as `b230c6f8d3` on 0.17.1 and `91a12be560`/`43e95d11c0` on d924), the Dwarf2 abbreviation fix, the
reference comparisons in the tests, CI, and finally "Order-independent rules whenever the thread count
is automatic" (`0cb523594c` and `0f5af2d173`). `817ebbbd29` (the lazy file lock) was not needed:
`doc/remaining-gaps.md` 3.12 says the ports keep the AST, so they do not reload it.

## Versions and packaging

The flake on each branch names the version (`0.17.1+parallel-sema`, `0.18.0-dev.349+parallel-sema`),
uses that version's test steps (no `-Dskip-cbe`; `test-cases` instead of `test-errors`), and starts with
an empty `prebuilt.json`, so Nix builds from source. Gap 1.1: no release exists yet for the ports.

## Walkthrough: the running example on each branch

What the same commands give on each branch, from the code and docs (not run):

| Command | master branch | 0.17.1 and d924 branches |
|---|---|---|
| `zig build-exe main.zig` | analysis threads, hash names | the same |
| `zig build-exe main.zig -fllvm-parts=2` | 2 LLVM parts | the same, with LLVM 22 on 0.17.1 |
| `zig build-obj main.zig -ofmt=c --sema-threads=2` | sorted C output (`-freproducible` on by default) | the same |
| `zig build-exe main.zig -fno-llvm -fnew-linker -fstrip --sema-threads=2` | sorted ELF layout (chapter 8) | arrival order: `reproducibleSupported` says no, so the default is off |
| the same with `-freproducible` | allowed | an error: "not implemented for this output yet" |

The last two rows are the visible effect of leaving the Elf2 layout out of the ports.

## Open difference on d924

`doc/remaining-gaps.md` 3.5: on `parallel-sema-0.18-d924f83bf` with one thread, some anonymous
constants are named one lower than stock (`__anon_2202` vs `__anon_2203`). "One intern happens
elsewhere. Code is identical." Not explained yet.
