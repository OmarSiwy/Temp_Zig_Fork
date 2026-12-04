# 7. The LLVM side: N modules instead of one

## Terms

**LLVM module.** One unit of LLVM IR: a list of functions and global variables. LLVM optimizes and
compiles one module at a time, and one module belongs to one thread at a time.

**IR builder.** Zig's own code that writes LLVM IR (`std.zig.llvm.Builder`). Upstream has one
`llvm.Object` holding one builder, so one module.

**Optimization levels.** Debug compiles at O0: LLVM optimizes nothing across functions. ReleaseFast
and ReleaseSafe run the full optimizer, which inlines functions into each other and so needs to see
callers and callees together.

**LTO** (link-time optimization). Instead of machine code, the compiler writes LLVM bitcode, and the
linker (LLD) optimizes everything it gets together. **Full LTO** merges all bitcode into one module
and optimizes it on one thread. **ThinLTO** keeps the modules apart: each module carries a small
**summary** (what it defines, what it calls). A "thin link" reads only the summaries, decides which
functions each module should import from the others, and then optimizes and compiles each module on
its own thread.

## The idea

Upstream builds all IR into one module behind one lock. So even with N analysis threads, every
thread that finishes a function would queue on that one lock to add its IR. This is why
`semaWorkerCount` refuses threads with LLVM unless there is more than one module (chapter 3).

The fork splits the program into N modules called **parts** (`-fllvm-parts=N`, at most 16). Each part
has its own builder and its own lock. Every function and global goes to exactly one part, chosen by
its content identity (chapter 4), so the split is the same on every run.

What happens to the N parts afterwards depends on the mode:

| `-flto` | Debug | ReleaseFast, ReleaseSafe | Files the linker gets |
|---|---|---|---|
| none, `-fllvm-split=codegen` (default) | each part compiled on its own, in parallel | parts joined, optimized as one module, then split again N ways for code generation | N objects |
| none, `-fllvm-split=thin` | as above | each part is a thin module; the compiler runs the thin link itself, then optimizes and compiles parts in parallel | N objects |
| `full` | parts joined; LLD optimizes | parts joined; LLD optimizes on one thread | 1 bitcode file |
| `thin` | each part a thin module; LLD runs ThinLTO | same, and LLD can import between Zig parts and C objects | N bitcode files |

(From `doc/parallel-sema.md`, "LTO and splitting".) The same, as a picture:

![Five rows: Debug compiles parts in parallel; split=codegen joins, optimizes on one thread, then splits; split=thin does a thin link then parallel optimization; flto=full joins for LLD; flto=thin hands N thin bitcode files to LLD](img/07-llvm-modes.svg)

Why Debug is the easy case: at O0 LLVM optimizes nothing across functions, so cutting the program
into parts changes nothing about each function's machine code. Why release is hard: the optimizer
needs callers and callees in one module to inline. The default release mode therefore joins the parts
back before optimizing, which keeps every optimization, but leaves the optimizer on one thread. That
is why ReleaseFast only gets 1.1x (chapter 1). `-fllvm-split=thin` trades some cross-part inlining for
3.9x.

## When there are several parts

```zig
// src/Compilation.zig:2700-2725, llvmPartCount, trimmed
pub fn llvmPartCount(comp: *const Compilation) u32 {
    if (comp.llvm_parts <= 1) return 1;
    if (!build_options.have_llvm) return 1;
    if (!comp.config.use_llvm or !comp.config.use_lib_llvm) return 1;
    if (comp.config.incremental) return 1;
    if (comp.config.any_fuzz or comp.config.san_cov_trace_pc_guard) return 1;
    if (comp.llvm_opt_bisect_limit >= 0) return 1;
    if (comp.root_mod.optimize_mode == .small) return 1;
    switch (comp.config.output_mode) {
        .Exe => {},
        .Lib => if (comp.config.link_mode != .dynamic) return 1,
        .Obj => return 1,
    }
    if (comp.emit_asm != null) return 1;
    switch (comp.getTarget().ofmt) {
        .elf, .coff, .wasm => {},
        // ponytail: one part on Mach-O. With several, a weak export defined in one part is
        // undefined at link time (ci/macho-repro.sh, group zig_and_c). Lift this once that passes.
        else => return 1,
    }
    ...GPU targets return 1...
    return @min(comp.llvm_parts, max_llvm_parts);
}
```

The reason for each exclusion is in the doc comment above it:

- Executables and shared libraries only, because Zig runs the final link there, so the hidden
  symbols the parts share never leave the output. A static library made of N parts would expose
  them, and two Zig libraries could clash.
- Not ReleaseSmall: its size passes (outliner, global merging) work best on one module.
- Not incremental: a part cannot tell which of its declarations other parts stopped using.
- Not with fuzzing, `-fopt-bisect-limit`, `-femit-asm`, GPU targets.
- Not Mach-O for now, because of a weak-export bug found by `ci/macho-repro.sh`.

With several parts, the LLVM backend counts as able to run on separate threads:

```diff
// src/Zcu.zig, backendSupportsFeature
+    if (feature == .separate_thread and zcu.comp.llvmPartCount() > 1) return true;
```

`-fllvm-parts` defaults to 1, so this is opt-in. `doc/remaining-gaps.md` 4.2 proposes a Debug default
of 8, awaiting a decision.

## Routing: which part gets what

`src/Zcu/LlvmParts.zig` holds the parts and the routing rules:

```zig
// src/Zcu/LlvmParts.zig:36-50
pub const Part = struct {
    /// Guards `object` and `batch`.
    mutex: Io.Mutex align(std.atomic.cache_line) = .init,
    object: ?LlvmObject.Ptr = null,
    batch: std.ArrayList(Request) = .empty,
    /// Guards `pending`. A leaf lock.
    pending_mutex: Io.Mutex = .init,
    pending: std.ArrayList(Request) = .empty,
};

// src/Zcu/LlvmParts.zig:89-91
pub fn partOf(zcu: *const Zcu, identity: u64) u32 {
    return @intCast(identity % zcu.llvm_parts.len);
}
```

The rules from the file header:

- A declaration goes to the part its identity selects. Other parts refer to it by name: they create
  a placeholder while lowering, and turn it into an LLVM declaration at flush (`declareForeignNavs`),
  when every type and attribute is known.
- An anonymous constant, `__zig_tag_name_*` and `__zig_is_named_enum_value_*` go to the part their
  identity selects. A part that needs one declares it and asks the owner to define it through the
  owner's `pending` list.
- An export goes to the part of its target, because an LLVM alias must be in the same module as what
  it names.
- The error name table and module-level assembly go to part 0.
- Debug info for a type: every part that uses the type builds its own.

**Locking rule.** A thread holds at most one part's mutex, and never waits for analysis while holding
it. Requests for another part go into that part's `pending` list, whose mutex is a leaf. Whoever
takes the part next processes the requests:

```zig
// src/Zcu/LlvmParts.zig:105-124, acquire
    part.mutex.lockUncancelable(io);
    ...
    {
        part.pending_mutex.lockUncancelable(io);
        defer part.pending_mutex.unlock(io);
        std.mem.swap(std.ArrayList(Request), &part.pending, &part.batch);
    }
    defer part.batch.clearRetainingCapacity();
    for (part.batch.items) |request| switch (request) {
        .uav => |uav| _ = try object.lowerUavRef(uav.val, uav.@"align", uav.@"addrspace"),
        .enum_tag_name => |ty| _ = try object.getEnumTagNameFunction(.fromInterned(ty)),
        ...
    };
```

Without this, thread 1 holding part A and wanting part B, while thread 2 holds B and wants A, would
deadlock. `LlvmParts.finish` (end of file) drains every pending list before flush.

## Symbol names and linkage

In one module, a function that is not exported is `internal` (only visible in this module). With N
parts, part 2 must be able to call a function defined in part 5, so such symbols become `external`
with `hidden` visibility (visible to other parts, but not exported from the final binary):

```zig
// src/codegen/llvm.zig:303-311
    fn setUnexportedLinkage(o: *Object, global: Builder.Global.Index) void {
        if (o.isShared()) {
            global.setLinkage(.external, &o.builder);
            global.setVisibility(.hidden, &o.builder);
        } else {
            global.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        }
    }
```

Since parts link to each other by name, names must be unique across the whole program. Fully
qualified names are not unique (two local `const S = struct {...}` in one function), and the LLVM
builder silently numbers duplicates (`.2`, `.3`) in arrival order. So with several parts, names get
the identity appended:

```zig
// src/codegen/llvm.zig:350-370, navGlobal
        const llvm_name = if (o.isShared()) name: {
            // Fully qualified names are not unique: think of two structs named `S` in one function.
            const id = try Zcu.Identity.ofNav(.{ .zcu = o.zcu, .tid = o.tid }, nav_id);
            const name = try o.builder.strtabStringFmt("{s}${x:0>16}", .{ fqn, id });
            break :name if (nav.getExtern(ip) == null) try o.uniqueName(name) else name;
        } else try o.builder.strtabString(fqn);
```

and anonymous constants become `__anon_<16 hex>` instead of `__anon_<intern pool index>`. If a part
ever makes up one name for two different things (a 64-bit collision), `uniqueName` records it in
`NameClashTable`, and `Compilation.flush` refuses to emit anything; `--debug-llvm-name-clash` forces
this to test it (`test/llvm_parts/run.sh` check 5).

Smaller details in `src/codegen/llvm.zig`:

- `__zig_errors_len` becomes `__zig_errors_len.part{N}` (commit `aacc91e4c6`): if all parts used one
  name, LLVM would number them when joining, and the numbers could differ between runs.
- Parts other than 0 only declare the error name table; part 0 defines it.
- `genModuleLevelAssembly` returns early for parts other than 0. A program with module-level assembly
  is always joined (`joinLlvmParts`), because assembly can define macros and section state that other
  code depends on.

## Flush: what happens to the parts

`Compilation.flush` decides with two functions:

```zig
// src/Compilation.zig:2756-2780
fn joinLlvmParts(comp: *const Compilation, zcu: *const Zcu) bool {
    if (zcu.llvm_object_basename == null) return true;
    if (zcu.global_assembly.count() != 0) return true;
    if (comp.emit_llvm_ir != null or comp.emit_llvm_bc != null) return true;
    if (comp.time_report != null or debugLogScopeEnabled("opt-llvm-ir")) return true;
    return switch (comp.config.lto) {
        .full => true,
        .thin => false,
        .none => comp.root_mod.optimize_mode != .debug and comp.llvmSplit() == .codegen,
    };
}
fn llvmPartsThin(comp: *const Compilation) bool {
    return switch (comp.config.lto) {
        .thin => true,
        .full => unreachable, // joined
        .none => comp.root_mod.optimize_mode != .debug and comp.llvmSplit() == .thin,
    };
}
```

`flushLlvmParts` (`src/Compilation.zig:3585`) serializes every part on its own task. If not joined,
each task also compiles its part to an object (`flushLlvmPart`, line 3654), first sorting it through
`ZigLLVMLinkParts` with one module so the object is the same on every run (chapter 8). If joined, the
bitcodes are loaded into one module (`loadGeneratedParts(..., .whole)`) and passed to `libllvm.emit`.

## Walkthrough: the running example in two parts

`zig build-exe main.zig -fllvm-parts=2 --sema-threads=2`. The part of a declaration is its identity
modulo 2. The real identities are hashes I did not compute, so suppose `first` lands in part 0 and
`second` in part 1.

| Step | Part 0 | Part 1 |
|---|---|---|
| 1. T1 finishes analyzing `first`, takes part 0's mutex, lowers it | defines `main.first$<h1>`: linkage external, visibility hidden | |
| 2. T2 finishes `second`, takes part 1's mutex, lowers it. `second` calls `first`. | | `navGlobal(first)` creates a placeholder named `main.first$<h1>`, with no type yet |
| 3. Both functions are exported | export alias `first` | export alias `second` (an alias must live in the module of what it names) |
| 4. `LlvmParts.finish`, then each part's `flush`: `declareForeignNavs` | | the placeholder becomes a declaration of `fn () u32`, external, hidden |
| 5. The constants `limit * 2`, `@sizeOf(...)` were folded at compile time, so no `__anon_` constant is needed here. If one were, the part its identity selects would define it and the other would ask through `pending`. | | |

Neither thread ever held both mutexes. If T2 had needed something defined in part 0, it would have
pushed a request onto part 0's `pending` list and gone on.

What happens next depends on the mode:

- **Debug**: each part is sorted on its own task (`ZigLLVMLinkParts` with one module) and compiled at
  O0 to its own object, `<name>.part0.o` and `<name>.part1.o`. The linker resolves the hidden call from
  part 1 to part 0. Hidden means the symbol is not exported from the final executable.
- **ReleaseFast, default**: `ZigLLVMLinkParts` joins both modules into one and makes `main.first$<h1>`
  internal again (it was external only so part 1 could reach it). The optimizer now sees `first` and
  `second` together and may inline `first` into `second`, exactly as with one part. Then
  `SplitModule` cuts the optimized module in two for code generation.
- **ReleaseFast, `-fllvm-split=thin`**: each part is optimized for ThinLTO and written with a summary.
  The thin link reads the summaries, sees that part 1 calls `main.first$<h1>` in part 0, and can import
  `first`'s body into part 1 so it can still be inlined. `first` and `second` stay visible because
  they are in the list of exports (`LlvmParts.exportNames`).

## The C++ in `src/zig_llvm.cpp`

About 475 new lines. Four pieces:

### `ZigLLVMLinkParts` (line 761): join N modules

Parses each part's bitcode, links them with `llvm::Linker`, and if `internalize` is set, makes every
hidden external symbol internal again (they were external only so parts could reach each other):

```cpp
        if (internalize) {
            for (GlobalObject &go : dest->global_objects()) {
                if (!go.isDeclaration() && go.hasExternalLinkage() && go.hasHiddenVisibility()) {
                    go.setLinkage(GlobalValue::InternalLinkage);
                }
            }
        }
        sortModule(*dest);
```

So after joining, the module is what one part would have been, except for order, which `sortModule`
fixes (chapter 8).

### `ZigLLVMTargetMachineEmitSplit` (line 481): optimize once, compile N ways

The default release mode:

1. Run the normal pipeline on the whole module (calls `ZigLLVMTargetMachineEmitToFile` with no object
   output).
2. Rename local symbols without a dot by appending `.zigpart`. `SplitModule` makes locals external,
   and optimizer-created locals named like C symbols (`str`) must not meet a C symbol of the same name.
3. `SplitModule` cuts the module N ways. Each part is written to bitcode and compiled on a thread pool
   of at most `-j` threads, each with its own `LLVMContext` and target machine.

Commit `c4e59ad02f` notes that LLVM 23 removed `llvm::splitCodeGen`, which used to do this, so the
fork does it with `SplitModule` and its own thread pool. Thread count follows `-j`, but the number of
parts does not: "it decides what is in each object" (comment in the code).

### Thin modules: `thin_summary` in `ZigLLVMTargetMachineEmitToFile`

```diff
// src/zig_llvm.cpp, ZigLLVMTargetMachineEmitToFile
     if (opt_level == OptimizationLevel::O0) {
       module_pm = pass_builder.buildO0DefaultPipeline(...);
+    } else if (options->thin_summary) {
+      module_pm = pass_builder.buildThinLTOPreLinkDefaultPipeline(opt_level);
     } else if (options->lto) {
 ...
-        WriteBitcodeToFile(llvm_module, *dest_bin);
+        if (options->thin_summary) {
+            const ModuleSummaryIndex &index = module_am.getResult<ModuleSummaryIndexAnalysis>(llvm_module);
+            WriteBitcodeToFile(llvm_module, *dest_bin, /*ShouldPreserveUseListOrder=*/false, &index,
+                /*GenerateHash=*/true);
```

A finding from the planning notes: in upstream, `-flto=thin` is not ThinLTO for Zig code. Upstream
writes bitcode without a summary, which LLD treats as a regular (full) LTO module, so Zig and C code
are optimized apart. With one part the fork still writes what upstream writes. Real ThinLTO for Zig
code needs `-fllvm-parts` above 1 (`doc/parallel-sema.md`).

### `ZigLLVMThinLink` (line 831): the thin link inside the compiler

For `-fllvm-split=thin` without LTO. It uses `lto::LTO` with the in-process thin backend, which is
what LLD itself calls. Commit `4a80746831` explains why not the `ThinLTOCodeGenerator` that issue #9
named: that legacy API has no code model setting and no thread count. The function gives LLVM the
symbol resolution a linker would have computed:

```cpp
            resolution.Prevailing = !symbol.isUndefined();       // each definition is in one part
            // A symbol without an IR name comes from assembly, which LLVM cannot see into.
            resolution.VisibleToRegularObj = symbol.getIRName().empty() || symbol.isUsed() ||
                kept.contains(symbol.getIRName());               // only Zig's exports stay visible
```

The exports come from `LlvmParts.exportNames`. Everything else the parts share becomes internal
where no other part needs it. The output is N ordinary object files, which any linker accepts,
Mach-O included.

The port to 0.17.1 needed one change here (`ec25e50032`): 0.17.1 turns loop vectorization off
(LLVM issue 186922), and the thin link had turned it on.

## Flag rules and `-flto`

```zig
// src/main.zig, buildOutputType
    if (llvm_split) |split| switch (create_module.resolved_options.lto) {
        .none => {},
        .full => if (split == .thin) {
            fatal("-flto=full and -fllvm-split=thin contradict each other: full LTO optimizes the program as one module", .{});
        },
        .thin => if (split == .codegen and llvm_parts > 1) {
            fatal("-flto=thin with -fllvm-parts above 1 gives the linker one thin module per part, which -fllvm-split=codegen contradicts", .{});
        },
    };
```

Two older behaviors changed (commit `4b511b04bf`):

- **LTO used to force one part**, and one part meant no analysis threads with LLVM. So `-flto` also
  switched off `--sema-threads`. Now `llvmPartCount` ignores LTO, and `joinLlvmParts` decides what
  happens afterwards.
- **`-flto` in a Debug build picked a self-hosted backend**, forced LLD on, and failed an assertion
  in `link.File.open`. Now `-flto` selects the LLVM backend, and `-flto -fno-llvm` is an error:

  ```diff
  // src/Compilation/Config.zig
  +        if (options.lto != null and options.lto != .none and target_util.hasLldSupport(target.ofmt)) {
  +            if (options.use_llvm == false or !build_options.have_llvm) return error.LtoRequiresLlvmBackend;
  +            if (!target_util.hasLlvmSupport(target, target.ofmt)) return error.LlvmLacksTargetSupport;
  +            break :b true;
  +        }
  ```

In `src/link/Lld.zig`, every linker now takes its ZCU objects from `Compilation.zcuObjectPaths` (LLD
used to open only the single object; `c4e59ad02f`), and with `-flto=thin` LLD's ThinLTO jobs are
bounded by `-j` (`--thinlto-jobs`, `-OPT:lldltojobs`).

## Status of this part

`doc/parallel-sema.md` still says of the LTO section: "none of it has been compiled or run;
`test/lto/run.sh` is the check" (from commit `520709e2f0`). Later commits and README.md contradict that
for at least part of it: README reports a measured 114 s ReleaseFast build with `-fllvm-split=thin`, and
`test/parallel_all.sh` runs `test/lto/run.sh` in CI (with the Windows and WASI links skipped:
`LTO_SKIP_CROSS=1`). Which rows of the LTO table have actually passed is not recorded in the files I
read; treat that sentence in the doc as out of date rather than as a statement of which rows work.

Upstream's direction differs: it wants N threads building IR into one module (GitHub #20635), plans to
delete `zig_llvm.cpp` (GitHub #25492), and has said splitting "isn't appropriate for release builds
because it hinders optimization" (chapter 12).
