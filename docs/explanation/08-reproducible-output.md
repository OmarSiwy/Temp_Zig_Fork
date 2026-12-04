# 8. Reproducible output

## The idea

Chapter 4 made the *meaning* of the output independent of thread timing: same names, same errors,
same machine code per function. The *bytes* of the output file can still differ, because things are
laid out in the order they arrive.

Example from issue #12:

```zig
// a.zig
pub fn f() void {}
// b.zig
pub fn g() void {}
```

Run 1: `f`'s code reaches the linker first and lands at 0x1000, `g` at 0x1040. Run 2: the other way
round. Same program, different file, different checksum. "Reproducible" means: same input, same bytes,
every run. It matters for caching, for verifying builds, and for finding real differences with a diff.

Two ways to fix it:

- **Make arrival order fixed.** Hold every function back until analysis ends. Issue #12 rejects this:
  machine code waiting to be linked is much bigger than its AIR (upstream caps AIR in flight at 10 MiB
  to stay under about 500 MiB), and it would undo the overlap of analysis, codegen and linking.
- **Sort at flush.** Let things arrive in any order, and put everything into a fixed order just
  before the final layout. The fork does this.

The sort key for linker tables:

```zig
// src/link.zig:399-413
pub const SortKey = struct {
    /// Fully qualified name, or a P7 name such as "__anon_" ++ 16 hex digits.
    bytes: []const u8,
    /// P7 identity hash (`Zcu.Identity`).
    identity: u64,
    /// What the key belongs to: an index into the caller's own table.
    index: u32,
    pub fn lessThan(_: void, a: SortKey, b: SortKey) bool {
        return switch (std.mem.order(u8, a.bytes, b.bytes)) {
            .lt => true,
            .gt => false,
            .eq => a.identity < b.identity,
        };
    }
};
```

The identity breaks ties because fully qualified names are not unique.

## The flag and its switches

`-freproducible` / `-fno-reproducible`. The default, set in `Zcu.reset`:

```zig
// src/Zcu.zig, reset
    // Several LLVM parts make the output depend on thread timing with one analysis thread too:
    // functions are then lowered on pool threads and reach each part in arrival order.
    zcu.sema.reproducible_resolved = zcu.sema.config.reproducible orelse
        ((zcu.sema.config.threads > 1 or comp.llvmPartCount() > 1) and !comp.config.incremental and
            SemaParallel.reproducibleSupported(&comp.config, zcu.getTarget().ofmt));
```

So: on by default when output could depend on timing, the build is not incremental, and the output
path supports sorting. Which paths support it:

```zig
// src/Zcu/SemaParallel.zig:59-103, trimmed
pub const reproducible_enabled = struct {
    pub const llvm = false;
    pub const elf2_static = true;
    pub const elf2_dynamic = false;
};

pub fn reproducibleSupported(config: *const Compilation.Config, ofmt: std.Target.ObjectFormat) bool {
    if (ofmt == .c) return true;
    if (config.use_llvm) {
        if (!reproducible_enabled.llvm) return false;
        ...
    }
    if (!reproducible_enabled.elf2_static) return false;
    if (ofmt != .elf or !config.use_new_linker) return false;
    if (config.debug_format != .strip) return false;
    return switch (config.output_mode) {
        .Obj => false,
        .Exe => reproducible_enabled.elf2_dynamic or (config.link_mode == .static and !config.pie),
        .Lib => reproducible_enabled.elf2_dynamic and config.link_mode == .dynamic,
    };
}
```

Today that means: the C backend (`-ofmt=c`), and static, stripped, non-PIE executables from the new
ELF linker (`-fnew-linker`) with a self-hosted backend. An explicit `-freproducible` elsewhere, with
threads or parts, is an error (`src/main.zig`, the `timing_dependent` check).

The history of the LLVM switch: commit `1901d469bc` turned it on "for the first combined build;
whatever does not pass its check goes off again". Commit `fe7e2d7608` turned it off: "optimized IR
and Debug debug info still differ between runs (test/llvm_parts/run.sh)". That is
`doc/remaining-gaps.md` item 3.1.

Note: `doc/parallel-sema.md`'s flag table used to say the default covered "`-ofmt=c` so far" and that
the ELF path was "switched off until tested", although the code says `elf2_static = true`. The doc now
matches the code.

## The C backend

`link/C.zig` flush: declarations are emitted in key order instead of arrival order:

```zig
// src/link/C.zig, flush
    if (zcu.sema.reproducible()) {
        const keys = try arena.alloc(link.SortKey, need_navs.count());
        for (keys, need_navs.keys(), 0..) |*k, nav, i| k.* = .{
            .bytes = ip.getNav(nav).fqn.toSlice(ip),
            .identity = Zcu.Identity.ofNav(pt, nav) catch |err| return diags.fail("{t}", .{err}),
            .index = @intCast(i),
        };
        std.mem.sort(link.SortKey, keys, {}, link.SortKey.lessThan);
        ...rebuild need_navs in that order...
    }
```

C requires declarations before use; the forward declarations the backend already emits keep that
rule, whatever the order of definitions.

In `src/codegen/c.zig`, every name that printed an InternPool index now prints the identity under
`-freproducible` (`IdSuffix`, line 8117): `__anon_*`, `zig_tagName_*`, `zig_never_tail_*`,
`zig_never_inline_*`, and Nav names. Loop labels `zig_loop_N` were numbered by AIR index, which can
differ by order; they are now numbered in emission order (`loopId`, line 4395).

One bug came from doing this halfway (`549094e5f7`). For `@call(.never_tail, f, ...)` the backend
emits a wrapper `zig_never_tail_<name>__<id>` and calls it. The definition was switched to `idOfNav`,
but the call in `airCall` still printed the index. With `-freproducible`, which is the default for
`-ofmt=c` with threads, the call named a function that did not exist. Both places use `idOfNav` now.

Commit `36dea6cf5a` (chapter 4, dropping comptime-call AIR) was the last piece for C: its message
says 10 shuffled orders and 10 runs at 8 threads then wrote the same bytes with `-ofmt=c`.

## Walkthrough: the running example, linked twice

`zig build-exe main.zig -fno-llvm -fnew-linker -fstrip --sema-threads=2` gives a static, stripped
executable from the self-hosted x86_64 backend and the new ELF linker, one of the outputs where
`-freproducible` is on by default. Suppose the program also has one anonymous constant (larger
programs always have some), named `__anon_<hash>` because of chapter 4.

1. **Arrival.** Each function's machine code reaches the linker thread when its code generation
   finishes. In run 1, T2 finished `second` before T1 finished `first`; in run 2 it was the other way
   round. Each declaration got its node in `.text` (or `.rodata`) on first mention, so the order of
   nodes, the symbol table and the string table all differ between the runs.
2. **`canonicalize`** at flush computes a `SortKey` for each node: the name, then the identity.
   `__anon_<hash>` < `main.first` < `main.second` by bytes (`_` sorts before `m`). It reorders the
   children of each section with `permuteChildren`, and `compact` lays the file out again from the tree.
   Every node that moved is marked, so relocations (the call from `second` to `first`) are written again
   with the new addresses.
3. **`sortSymtab`** and **`sortShdrs`** put the symbol table and the section headers into name order
   and rebuild their string tables.
4. Both runs now write the same bytes.

![Run 1 and run 2 place main.second, main.first and an anonymous constant in different orders; after canonicalize both have __anon, main.first, main.second](img/08-sort-at-flush.svg)

With the C backend (`-ofmt=c`) the same program goes through `link/C.zig`'s sort instead: `first` and
`second` are emitted in key order, and every name that used to contain an InternPool index (such as an
`__anon_` constant or `zig_tagName_` helper) contains the identity.

## The new ELF linker (`Elf2`)

About 890 added lines in `src/link/Elf2.zig`. The linker keeps the output file as a tree of movable
**nodes** (`src/link/MappedFile.zig`): each section is a node, each function's code is a child node.
New nodes are appended in arrival order. The fork adds a canonical layout pass called from flush:

```zig
// src/link/Elf2.zig, flushInner
    try elf.flushFiles();
    // Before `prepareDynamic`, whose size depends on what the tables need.
    if (elf.reproducibleDynamic()) try elf.rebuildDynamic(arena);
    try elf.prepareDynamic();
    const reproducible = if (comp.zcu) |zcu| zcu.sema.reproducible() else false;
    if (reproducible) try elf.canonicalize(arena, comp.zcu.?);
    try elf.updateSegmentLoadAddresses();
    ...
    while (try elf.idle()) {}
    ...
    // Symbol and section indices in memory no longer match the file after this, so it must come
    // last.
    if (reproducible) {
        if (elf.reproducibleDynamic()) try elf.sortDynamic(arena);
        try elf.sortSymtab(arena);
        try elf.sortShdrs(arena);
    }
```

What each step does:

- **`canonicalize`** (`src/link/Elf2.zig:12817`): puts sections, input sections and declarations
  into key order (`sortChildNodes` with `nodeSortKey`), shrinks leaf nodes to their used size
  (`trimLeafNodes`; nodes grow by a factor, so their spare space depended on history), sorts the GOT
  by the symbols it serves (`sortGot`), then lays the whole file out again.
- **`MappedFile.permuteChildren` and `compact`** (`src/link/MappedFile.zig:2623`, `:2681`): upstream's
  `MappedFile` could add and move children but not reorder them. `permuteChildren` relinks a parent's
  children in a given order; `compact` then lays out the whole file from the tree alone, so "two files
  with equal trees have equal bytes, however their nodes were added, grown, and moved". Every moved
  node is marked, and the linker already re-applies relocations of moved nodes (incremental linking
  relies on that). There is a fuzz test against the obvious version: append the same children to a
  plain buffer in the final order, and compare bytes.
- **`sortSymtab`** (`:13263`): sorts `.symtab` and rebuilds `.strtab` in that order. It edits the
  finished bytes without updating memory, which the comment justifies: `.symtab` indices appear
  nowhere else in an executable, and reproducible builds are never incremental, so the linker does not
  run again.
- **`sortShdrs`** (`:13386`): sections created by a `linksection` or a link input got indices in
  arrival order; this sorts their headers by name and rewrites every place that stores a section index.

**Link inputs that finish during the build** (`7c4ef1ca45`, `src/link/Queue.zig`). Each C object
queues its own "load this object" task when its compilation ends, so linkers saw C objects in
completion order (upstream too). With `-freproducible` the queue holds `load_object`, `load_archive`
and `load_dso` tasks until no more can come, sorts them by kind, basename and parent directory name,
then loads them:

```zig
// src/link/Queue.zig:109-112
fn holdsInputs(comp: *const Compilation) bool {
    const zcu = comp.zcu orelse return false;
    return zcu.sema.reproducible();
}
```

The parent directory breaks the tie between `a/util.c` and `b/util.c` (test `test/elf_repro/a/util.c`,
`b/util.c`). The price: those inputs are parsed after the last one is ready, not overlapped; "not
measured yet" says the commit. Upstream's issue #36946 proposes the same idea.

**Linker-made names.** `__anon_N` and `__lazy_<kind>_N` used arrival numbers in every self-hosted
linker. `link.uavName`/`link.lazyName` (`src/link.zig:422ff`) give `__anon_<16 hex>` under
`order_independent`, claimed in `NameClashTable`. The COFF, old ELF (`Elf/ZigObject.zig`), Mach-O and
Wasm linkers call them.

### Dynamic linking (E6): written, switched off

For a dynamic executable, PIE or shared library, sorting is not enough. Commit `6c0eaf6c03` explains:
the sizes of `.hash`, `.rela.dyn`, `.rela.plt`, the PLT and `.dynstr` record what was added and later
removed (a symbol first found in a shared object and later defined by Zig leaves a free relocation, a
dead PLT slot, a name and a version behind), and whether that happens depends on which task came
first. So `rebuildDynamic` (`:12770`) empties those tables at flush and refills them once from the final
state, in name order, and `sortDynamic` fixes what is left in the bytes. This is all behind
`elf2_dynamic = false`; `test/elf_repro/run.sh` checks 5 to 7 skip themselves until it is switched on
(`doc/remaining-gaps.md` 3.3: "written but has never run with its switch on").

Two Elf2 bugs fixed on the way: `3c4e3620c4` (count both GOT entries of a TLSGD pair, with a test in
`test/link/linux.zig`) and `f7bd6eb892` (`trimLeafNodes` reads the `.got` size from its header).

## LLVM: sorting modules

Even with one analysis thread, several parts make LLVM output timing-dependent: functions are lowered
on pool threads and reach each part in arrival order, and the IR builder writes them in that order.
`sortModule` in `src/zig_llvm.cpp` (line 675) puts a module in a content-only order:

1. Functions sorted by name.
2. Aliases sorted by name.
3. Named globals sorted by name; unnamed constants (mostly strings) follow in the order the sorted
   globals and functions mention them.
4. Unnamed local constants that nothing mentions are deleted. They would stay in front in arrival
   order, and at O0 the optimizer does not remove them (`0862c2620f`).
5. `sortDebugLists` (line 649): a compile unit's lists of global variables and enum types are sorted
   by content, and duplicate entries dropped.

`ZigLLVMLinkParts` calls it when joining, and also for a single part (`internalize = false`) before
that part is compiled on its own, so each Debug object is stable. `test/llvm_parts/run.sh` check 4
expects a stripped Debug build with 8 parts to give one sha256 in 10 runs, at 1 and at 8 threads.

What is still not stable (gap 3.1): optimized IR in release modes, and debug info order in Debug with
debug info. So `reproducible_enabled.llvm` stays false.

## Mach-O

`ci/macho-repro.sh` builds Mach-O output several times and compares hashes. Two findings
(`fe7e2d7608`, gap 3.2): Mach-O output differs between runs even from upstream's compiler with one
thread (a randomly named object directory is recorded), and with several parts a weak export defined in
one part is undefined at link time. So Mach-O is limited to one part, and the macOS workflow runs by
hand only. One small fix landed: `8976913767`, the Mach-O input sort breaks ties between equal
basenames.
