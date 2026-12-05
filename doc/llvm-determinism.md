# LLVM output with `-fllvm-parts` above 1: why runs differ, and how to fix it

State on 2026-12-04, branch `main`. Closes `doc/remaining-gaps.md` item 3.1 when the plan below is done.

**How this was made.** By reading only: the fork's sources, and LLVM 23.1.5's sources
(`/nix/store/d49aamjbrgmjngbql1q0n7awcfzikfbq-llvm-src-23.1.5`, cited as `llvm/...`). Nothing was
built or run. Every statement carries one of two marks:

- **[read]**: the cited lines say this.
- **[unverified]**: an inference, a prediction, or something that only a run can show.

## Summary

1. Each part is filled by several threads, so everything inside a part's bitcode is in arrival order
   [read]. Which part a thing goes to, and the names of functions and variables, come from content
   and are stable [read].
2. `sortModule` puts functions, aliases and variables of a module into name order. It runs *after*
   `llvm::Linker` has joined the parts, and it does not touch struct types [read].
3. **Release modes: struct types.** `llvm::Linker` merges named struct types by *structure*, and keeps
   the first one it meets of each shape. "First" is arrival order, because the parts are still
   unsorted when they are linked. So which LLVM type a function or constant uses differs between
   runs [read]. LLVM compares constants, `alloca`s, GEPs and call attributes by type identity, so
   `ConstantMerge` and, after it, `MergeFunctions` fold a different set of things on every run [read].
   That changes the number of globals and functions, hence the size [unverified that this is the
   whole of the observed difference].
4. **Debug with debug info: ties.** The two debug lists are sorted with keys that are not unique.
   The variable key is the fully qualified name, not `name$identity` as the commit message and the
   C++ comment say [read]. Equal keys keep arrival order.
5. One part is deterministic because it never runs more than one analysis thread with LLVM, whatever
   `--sema-threads` says [read]. So VerA's "parts=1 at 4 analysis threads: 6/6 identical" measured a
   one-thread build.
6. Nothing in LLVM 23 that these modes use was found to be nondeterministic in itself [read, for the
   code cited in "LLVM 23"; unverified for the optimizer as a whole]. `SplitModule`, the split's
   thread pool and the thin link are functions of their input.

Fix, in order: (1) lower container types as literal struct types when there are several parts,
(2) optionally sort each part before the linker sees it, (3) break the ties in the two debug lists,
(4) tests, then switch `reproducible_enabled.llvm` on.

## 1. One part against several: who runs what

| | One part | Several parts |
|---|---|---|
| Analysis threads | 1. `semaWorkerCount` returns 1 when the backend lacks `separate_thread` (`src/Zcu/PerThread.zig:456`); LLVM lacks it (`src/target.zig:995-999`) unless there are several parts (`src/Zcu.zig:4316`) | N |
| `updateFunc` (function bodies) | the analysis thread, one at a time (`src/Zcu/PerThread.zig:4823` asserts it) | codegen pool threads (`src/Zcu/PerThread.zig:2550`, `:4824`) |
| `updateNav`, `updateContainerType` | the analysis thread: the ZCU link queue is closed at the start (`src/Zcu/PerThread.zig:142-149`, `src/link/Queue.zig:194-206`) | the link thread (`src/link.zig:1973`, `:2019`) |
| IR builders | one `Object` | N, each behind `Part.mutex` (`src/Zcu/LlvmParts.zig:104-125`) |
| After analysis | `Object.flush`, `loadGeneratedBitcode`, `emit` (`src/Compilation.zig:3442`, `:3487`, `:3504`) | `flushLlvmParts`, then per mode: `ZigLLVMLinkParts`, `sortModule`, `SplitModule`, thin link |

So with one part there is one order in which things reach the one builder, and it is upstream's
[read]. That is the whole answer to "why is one part deterministic": it is the upstream path, with no
threads feeding the builder, no linker, no sort and no split.

Consequence for measurements: any order dependence of analysis itself (section 2.9) can only show up
in an LLVM build with several parts. A one-part build cannot rule it out.

## 2. Every source of variation on the parts path

### 2.1 Order inside a part: arrival order

`std.zig.llvm.Builder.toBitcode` writes its tables in the order in which entries were created: types
(`lib/std/zig/llvm/Builder.zig:14815`), variables, functions, aliases (`:15170`, `:15180`, `:15190`),
metadata (`:15726`) [read]. Three kinds of thread create entries (table above), so the order of
everything in a part's bitcode depends on timing.

What LLVM does with that order when it parses the bitcode:

| Thing | Follows bitcode order | Made stable today by |
|---|---|---|
| Function, alias, named variable lists | yes | `sortModule` (`src/zig_llvm.cpp:675-753`), by name |
| Unnamed variables | yes | `sortModule`: first mention from the sorted lists; dead ones erased |
| Use lists | yes | the write-and-parse at `src/zig_llvm.cpp:809-813`: the reader builds them in module order (`llvm/lib/Bitcode/Reader/BitcodeReader.cpp:7263-7275`) |
| Constant, attribute and metadata numbering | yes | the same write: `ValueEnumerator` walks the module (`llvm/lib/Bitcode/Writer/ValueEnumerator.cpp:591-607`) |
| A compile unit's enum and variable lists | yes | `sortDebugLists` (`src/zig_llvm.cpp:649-670`), **with ties** (2.6) |
| Struct type names, and which struct types are one type | yes | **nothing** (2.3, 2.4) |

### 2.2 Which part a thing goes to: stable

`partOf` is `identity % parts.len` (`src/Zcu/LlvmParts.zig:92-94`). Identities hash content only:
an `InternPool.Index` is replaced by the identity of what it points to (`src/Zcu/Identity.zig:143-154`,
`:290-314`), a declaration is its owner type plus its name (`:248-266`) [read]. Exports go to their
target's part, chosen on the main thread from a sorted list (`src/Zcu/LlvmParts.zig:182-213`); the
error name table is in part 0 (`:256-259`) [read].

[unverified] That every `InternPool.Key` kind hashes to the same value on every run. The compile
error for an unknown index-like enum (`src/Zcu/Identity.zig:321`) guards the obvious leak; I did not
check each key by hand.

### 2.3 Names

| Name | How it is made | Stable? |
|---|---|---|
| Function or variable of a declaration | `fqn$identity` (`src/codegen/llvm.zig:356-363`) | yes [read] |
| Anonymous constant | `__anon_<identity>` (`:3993-3999`) | yes [read] |
| `__zig_tag_name_*`, `__zig_is_named_enum_value_*` | `prefix_fqn$identity` (`:4167-4174`) | yes [read] |
| `__zig_errors_len` | `.part{N}` (`:4149-4154`) | yes [read] |
| Jump table | `__jmptab_{AIR index}${nav identity}` (`src/codegen/llvm/FuncGen.zig:1852-1861`) | yes if AIR indices are stable; with `order_independent` commit 36dea6cf5a removed the one known cause [unverified beyond that] |
| A second thing with the same name | `uniqueName` adds `$clash{d}` (`src/codegen/llvm.zig:316-326`) | error path only: the build fails |
| **Struct type of a container** | the fully qualified name (`:2941`, `:3031`, `:3059`); the builder numbers a duplicate `.2`, `.3` in arrival order (`lib/std/zig/llvm/Builder.zig:12406-12409`) | **no** [read] |
| Unnamed private constants (`lowerConstRef` `:3854`, error and tag name strings `:486`, `:4240`) | no name | ordered by first mention |
| `.zigpart`, `.zigpart.N` | after optimization, in module order (`src/zig_llvm.cpp:517-519`); `N` is the symbol table's counter (`llvm/lib/IR/ValueSymbolTable.cpp:58-64`) | as stable as the optimized module |
| `%T.N` given by LLVM | a counter per `LLVMContext`, raised on each clash while parsing (`llvm/lib/IR/Type.cpp:658-671`) | no: follows the order of the type tables |
| `llvm.used` | only fuzzing and SPIR-V tests fill it (`src/codegen/llvm.zig:910`, `:998`, `:1006`); both force one part | not a source |
| `!llvm.dbg.cu` | one unit per part, joined in part order | yes [read] |

Fully qualified names are not unique: every instance of a generic function that declares
`const Context = struct {...}` gives a type with the same name. `test/llvm_parts/main.zig:36-55` has
the two-`S` case on purpose.

### 2.4 The join: struct types are merged in arrival order (release modes, `-flto=full`)

`ZigLLVMLinkParts` parses part 0, constructs the linker on it, links parts 1 to N-1 into it, and only
then sorts (`src/zig_llvm.cpp:775-807`) [read]. What `llvm::Linker` does with struct types:

1. On construction it collects the struct types of the destination by walking its globals, then its
   functions, in list order (`llvm/lib/Linker/LinkModules.cpp:623`, `llvm/lib/Linker/IRMover.cpp:1670-1678`,
   `llvm/lib/IR/TypeFinder.cpp:34-90`). Each goes into a set whose key is *the element types and the
   packed flag*, not the name (`IRMover.cpp:1611-1640`). Of two types with the same shape, the first
   one stays in the set. The other stays in the module but is never a merge target [read].
2. For each source part, a named struct that has not been mapped yet is looked up in that set by
   shape. If a destination type of the same shape exists, the source type *becomes* that type and
   loses its name (`IRMover.cpp:228-232`). Otherwise the source type is added to the set and is the
   representative of its shape from then on (`:234-237`) [read].
3. Before that, names are tried: a source type `foo.S.7` is compared with the destination's `foo.S`
   and mapped to it if both have the same shape (`IRMover.cpp:685-691`, `:736-777`). The Zig builder's own
   `.2` looks exactly like LLVM's rename suffix here, so which Zig type holds the bare name matters
   [read].

The destination is part 0 in arrival order, and each source part is walked in arrival order. So:

- For every shape (`{ ptr, i64 }`, `{ i64 }`, `{ ptr, i64, i64 }`, ...), the representative is whichever
  Zig type of that shape a thread happened to put first into part 0, or into the first part that has
  one.
- Functions of part 0 keep the exact types Zig gave them. Functions and constants of parts 1 to N-1
  use the representative of each shape.

Example. `A` and `B` are different Zig structs, both `{ ptr, i64 }`. Part 0 uses both; part 3 defines
a constant of type `B`. Run 1: `A` is first in part 0, so part 3's constant gets type `%A`. Run 2:
`B` is first, so it gets type `%B`. The two joined modules are equivalent programs, and
`sortModule` gives both the same function and variable order, but they are not the same module.

Not affected by this: Debug without LTO, and the thin modes, where parts are not linked by
`ZigLLVMLinkParts` with more than one input (`src/Compilation.zig:2756-2767`). The thin modes meet the
same linker later, when a backend imports functions (`llvm/lib/Transforms/IPO/FunctionImport.cpp:1961-1967`),
with sorted parts but with the builder's arrival-order `.2` names.

A side effect worth knowing: `docs/explanation/07-llvm.md` says the joined module "is what one part
would have been, except for order". That is not so: with one part every Zig container has its own
LLVM type; after a join, parts 1 to N-1 share one type per shape. N parts can never equal one part
byte for byte. Run-to-run equality is the reachable goal.

### 2.5 Why the *size* differs

Where the backend puts named struct types [read]:

- constant initializers (`src/codegen/llvm.zig:3596`, `:3670`, `:3724`, `:3745`), and the unnamed zero
  constants of `lowerConstRef` (`src/codegen/llvm/FuncGen.zig:3796-3797`);
- `alloca` (`src/codegen/llvm/FuncGen.zig:5118`);
- `sret(%T)` on functions and call sites (`src/codegen/llvm.zig:2459`, `src/codegen/llvm/FuncGen.zig:796`), `byval`.

GEPs are not affected: this backend emits `[N x i8]` and `i8` GEPs (`src/codegen/llvm/FuncGen.zig:8106-8116`).

Where LLVM compares by type identity [read]:

- `ConstantMerge` keys on the initializer constant (`llvm/lib/Transforms/IPO/ConstantMerge.cpp:145`,
  `:182-185`), and a constant is its type plus its value. Two constants with equal bytes are merged
  when their types are the same LLVM type, and not merged when they are two types of the same shape.
  It is in the O3 module pipeline (`llvm/lib/Passes/PassBuilderPipelines.cpp:1716`).
- `MergeFunctions` runs right after it, "after ConstantMerge folded jump tables"
  (`PassBuilderPipelines.cpp:1718-1721`); Zig turns it on (`src/zig_llvm.cpp:312`). Functions that refer
  to merged constants become equal and are folded; functions that refer to unmerged ones are not.
- Two instructions are the same operation only if allocated type, GEP source type and call
  attributes are identical (`llvm/lib/IR/Instruction.cpp:915-927`, `:990-992`). CSE, GVN and
  SimplifyCFG's hoisting and sinking use that.

So the number of constants and functions that survive depends on which type was the representative.
Then two things amplify it:

- Inline cost. A callee that is one instruction shorter or longer can cross a threshold, and that
  moves whole bodies. In VerA's library one function holds 90-97% of the IR, so it is made of inlined
  code from every part [unverified: I did not see that module].
- The split. `SplitModule` puts a symbol into partition `MD5(name) % N`
  (`llvm/lib/Transforms/Utils/SplitModule.cpp:219-237`). Unnamed constants are named `.zigpart`,
  `.zigpart.1`, ... in module order just before (`src/zig_llvm.cpp:517-519`). One constant more or less
  shifts every later number, so every later unnamed constant can land in another object file. Layout,
  padding and what the linker can relax then differ.

This fits the evidence: Debug without debug info is identical (O0 never looks at type identity),
the small library is identical (few types share a shape and equal bytes), parts=8 differs more than
parts=4 (seven parts are merged into one instead of three). [unverified] That nothing else contributes.

### 2.6 Debug info lists: ties keep arrival order

`sortDebugLists` uses `stable_sort` with these keys (`src/zig_llvm.cpp:627-637`):

- variables: `(linkage name, name)`. The linkage name is `nav.fqn`, the name is `nav.name`
  (`src/codegen/llvm.zig:1153-1154`). Commit 69f55e79e5 and the comment at `src/zig_llvm.cpp:643` say the
  linkage name is `name$identity`; it is not [read]. The two `S.state` of
  `test/llvm_parts/main.zig:39`, `:48` have equal keys.
- enumerations: `(name, file, line, size in bits)`. Two different enums declared at one source
  position, for instance one per instance of a generic function, have equal keys if their sizes
  are equal [read].

Variables are appended on the link thread (`src/codegen/llvm.zig:1168`), in the order analysis threads
finish declarations. Enumerations are appended whenever a thread lowers the type
(`:2110`), from codegen threads too. Equal keys keep that order, and LLVM writes DWARF in list order
(`llvm/lib/CodeGen/AsmPrinter/DwarfDebug.cpp:1300`, `:1513`, `:1523`).

Checked and found stable [read]:

- A container update can reach a part after a function that uses the type. The type is then first
  given a placeholder (`src/link/ConstPool.zig:201-205`, `src/codegen/llvm.zig:1370-1393`) and lowered
  properly when the update arrives (`src/link/ConstPool.zig:159-162`). `LlvmParts.finish` delivers every
  update before flush (`src/Zcu/LlvmParts.zig:245-254`), references go through a forward reference that
  is resolved again (`src/codegen/llvm.zig:1416`), and the builder returns the same node for equal
  content. The end state does not depend on the order. Left-over nodes are unreachable and are not
  written back.
- Lazy `align` attributes are resolved when the bitcode is written (`lib/std/zig/llvm/Builder.zig:15045`),
  so the placeholder alignment of 1 never reaches LLVM for a complete type.

[unverified] That these two ties are all that makes "Debug, with debug info, 8 parts" differ. I found
no other source by reading. Section 5 says how to find out in one run.

### 2.7 What `sortModule` misses

| Thing | Status |
|---|---|
| Struct types | not a module list; 2.4. The fix is in Zig (step 1) |
| Ties in the debug lists | 2.6, step 3 |
| An unnamed constant that only metadata mentions | left in arrival order (`src/zig_llvm.cpp:727-745`). The backend makes none today: a by-ref constant in a `dbg.declare` is a named `__anon_` variable (`src/codegen/llvm/FuncGen.zig:162-175`) [read]. Not a source now |
| Comdats | the builder writes none (`lib/std/zig/llvm/ir.zig:228`, `:265`) |
| Aliases | sorted (`src/zig_llvm.cpp:678-684`) |
| Attribute groups, metadata numbers | not stored in a module; derived from the lists when written |
| Named metadata | `llvm.dbg.cu` in part order, `llvm.module.flags` fixed |
| ifuncs | none |

### 2.8 `SplitModule`, the split's threads, the thin link

- `SplitModule` with `PreserveLocals = false` makes every local external first
  (`llvm/lib/Transforms/Utils/SplitModule.cpp:243-252`), so only aliases are clustered with their target
  (`:145-147`, `:158-159`); clusters are visited in insertion order (`llvm/include/llvm/ADT/EquivalenceClasses.h:132`,
  `:160-161`), everything else goes by `MD5(name) % N` [read]. A function of the module it is given.
- The split's pool (`src/zig_llvm.cpp:528-560`): each task parses its own bitcode in its own context,
  builds its own target machine and writes its own file. The number of threads follows `-j`; the
  number of parts does not. No shared state decides content [read].
- The thin link (`src/zig_llvm.cpp:831-944`): parts are added in order, each module has one output,
  imports are done in sorted module-name order (`llvm/lib/Transforms/IPO/FunctionImport.cpp:374-382`),
  promoted locals are named after the module's content hash (`llvm/include/llvm/IR/ModuleSummaryIndex.h:1960-1964`),
  which Zig asks for (`src/zig_llvm.cpp:454`) [read]. The module identifier is the path of the `.bc` file
  (`src/zig_llvm.cpp:890`). With `zig build-exe` on the command line that path is in `tmp/<random>`
  (`src/Compilation.zig:3012`, `:3363`). [unverified] Whether any map keyed by that path changes a
  result. Step 5 removes the question.

### 2.9 Analysis-level differences that parts make visible

Not part of this plan, but they break "same bytes" too, and only a build with several parts runs
N analysis threads with LLVM:

- Error names that exist only at comptime get their integers in analysis order (difference 1 in
  `doc/parallel-sema.md`; `src/Zcu/SemaParallel.zig:86-87`). Those integers are in the error name table
  and in every `switch` that `airErrorSetHasValue` builds (`src/codegen/llvm/FuncGen.zig:5995-6006`).
- `--sema-threads=1` given explicitly uses counters in made-up names, any other setting uses hashes
  (`src/Zcu/SemaParallel.zig:358`, `src/main.zig:3636-3639`). "1 job = N jobs" therefore holds between
  `-j1` and `-jN` with `--sema-threads` left alone, not between `--sema-threads=1` and `--sema-threads=8`.

## 3. Fix plan

Code below is a sketch. It was not compiled.

| # | Step | Removes | Cost |
|---|---|---|---|
| 1 | Container types are literal struct types when parts are shared | 2.3 type names, 2.4, 2.5 | none at run time; types print as `{ ... }` in `-femit-llvm-ir` with several parts |
| 2 | Optional: sort each part before the linker sees it | any other dependence of the linker on order inside a part (none known after step 1) | one more parse and write of each part |
| 3 | Unique keys for the two debug lists | 2.6 | none |
| 4 | Tests, then `reproducible_enabled.llvm = true` | | about 60 more small builds in `test/llvm_parts/run.sh` |
| 5 | Optional hardening | 2.8 path question, jump table names | none |

Which modes need which step:

| Mode | 1 | 2 | 3 |
|---|---|---|---|
| (a) Debug, debug info, no LTO | no (O0 ignores types; needed only for equal bitcode) | no (each part is already sorted alone, `src/Compilation.zig:3687`) | **yes** |
| (b) ReleaseFast/Safe, default codegen split | **yes** | optional | if not stripped |
| (c) `-fllvm-split=thin` | **yes** (imports go through the same linker; the module hash covers type names) | no | if not stripped |
| (d) `-flto=full` | **yes** | optional | if not stripped |
| (d) `-flto=thin` | **yes** | no | if not stripped |

### Step 1: a container's LLVM type is its fields

Change: `src/codegen/llvm.zig`, `lowerType`, the three places that call `opaqueType` (`:2941`, `:3031`,
`:3059`). With several parts, return the literal struct type instead of a named one:

```zig
// :2941-2948, same shape at :3031 and :3059
const body = try o.structType(llvm_field_types.items);
// A named type is numbered by the builder in arrival order, and LLVM's linker merges named
// types of one shape with whichever came first. A literal type is its fields, in every part.
const ty = if (o.isShared()) body else named: {
    const named = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
    o.builder.namedTypeSetBody(named, body);
    break :named named;
};
try o.type_map.put(o.gpa, t.toIntern(), ty);
return ty;
```

Why it works: LLVM makes literal struct types unique by content in a context, and the linker passes
them through unchanged (`llvm/lib/Linker/IRMover.cpp:164`, `:198-199`, `:219-220`). No name, so no
`.2`, no `%T.N`, no lookup by name, no first-come representative. Type identity becomes a function
of content, which is the rule every other name in the parts already follows.

Why it is safe [read]: the three sites lower the fields before they create the named type, so no
type refers to itself by value; pointers are `ptr`. `lowerValue` already builds literal struct
constants where a value does not fit the named type (`need_unnamed`, `src/codegen/llvm.zig:3447-3745`),
and tuples are literal today (`:2950-2994`). One part keeps upstream's named types, so nothing changes
there. Nothing in the backend asks whether a struct type is named.

Rejected: keep names and make them unique (`fqn$identity`). It fixes the builder's numbering but
leaves LLVM's merge by shape in arrival order, so it needs step 2 as well. More code, more LLVM
time, and the only gain is readable type names in IR that is printed with several parts.

Test: T1, T3, T4, T6 below.

### Step 2 (optional): sort each part before `llvm::Linker` sees it

Change: `src/zig_llvm.cpp`, `ZigLLVMLinkParts`. For `n > 1`, put each part through what a single part
already gets (`:764-818` with `n == 1`): parse in a context of its own, `sortModule`, write; then parse
that into the linking context.

```cpp
// Before the loop at :775. One part in content order, as bitcode.
static bool canonicalPart(StringRef bitcode, SmallVectorImpl<char> &out, std::string &error) {
    LLVMContext context;
    auto parsed = parseBitcodeFile(MemoryBufferRef(bitcode, "zigpart"), context);
    if (!parsed) { error = toString(parsed.takeError()); return true; }
    sortModule(**parsed);
    raw_svector_ostream stream(out);
    WriteBitcodeToFile(**parsed, stream);
    return false;
}
```

Why: the linker's input is then N byte strings that are the same on every run, and the join is a
function of them. It also gives a property that a test can check directly: the bitcode of each part
is the same on every run.

After step 1 I know of nothing left that this removes: with literal types the linker's result for a
part does not depend on the order inside it (declarations merge by name, each definition is in one
part, unnamed constants are copied one by one, and the write-and-parse at `:809-813` discards use
lists) [read; unverified by a run]. Recommendation: leave it out, and add it only if T1 still fails
after step 1.

Cost: one more parse and write of all IR, serial on the flush thread. Debug builds already pay the
same per part. If it is added and shows in a profile: `ZigLLVMTargetMachineEmitSplit` already has
LLVM's thread pool (`src/zig_llvm.cpp:529`); run `canonicalPart` on one, bounded by `-j`.

Rejected: sorting inside `Builder.toBitcode` (issue #12, item 7). Every global, function and type
index in the builder would need a remap table, in `lib/std`, which upstream owns. The C++ sort exists.

### Step 3: unique keys for the debug lists

Change, `src/zig_llvm.cpp`:

- `debugGlobalKey` (`:627-631`): key on the symbol first. Variables are already in name order when
  `sortDebugLists` runs (`:752`), and their names are `fqn$identity`. So build the list from
  `m.globals()` instead of sorting it:

```cpp
// in sortDebugLists, replacing :651-657. One compile unit per part; a joined module keeps the
// order each part had, because stable_sort is no longer involved.
SmallVector<Metadata *, 0> sorted;
SmallPtrSet<const Metadata *, 32> listed;
SmallVector<DIGlobalVariableExpression *, 1> attached;
for (GlobalVariable &gv : m.globals()) {
    attached.clear();
    gv.getDebugInfo(attached);
    for (auto *expr : attached) if (listed.insert(expr).second) sorted.push_back(expr);
}
// Then, for each unit: its old operands that are in `listed`, in the order of `sorted`,
// followed by any that no variable carries (none today).
```

  A joined module has N units, so filter `sorted` by membership in each unit's old list.

- `debugEnumKey` (`:633-637`): after name, file, line and size, compare the enumerators (name, then
  value) and the name of the underlying type. Two enumerations that are equal in all of that and in
  scope are one node after parsing and are already dropped (`:659-663`).

Why not the one-line alternative, giving the variable `name$identity` as its DWARF linkage name
(`src/codegen/llvm.zig:1154`): it changes what debuggers show, in parts builds only.

Cost: none worth measuring. Test: T2, T5.

### Step 4: tests, then the switch

Add to `test/llvm_parts/run.sh` (section 4), run them 20 times in a row once, then set
`reproducible_enabled.llvm = true` (`src/Zcu/SemaParallel.zig:63`). The two existing checks stop
skipping. Drop the `grep`/`sed` that hides type names (`test/llvm_parts/run.sh:66-67`): with step 1
there are none to hide, and a test that hides them cannot see 2.4.

Then correct three texts: `docs/explanation/07-llvm.md` ("what one part would have been, except for
order"), `docs/explanation/08-reproducible-output.md` and the comment at `src/zig_llvm.cpp:643`
("a linkage name is unique"), `doc/remaining-gaps.md` 3.1.

### Step 5 (optional hardening, no known failure)

- Thin link: give each input a fixed identifier instead of its path
  (`src/zig_llvm.cpp:883-895`): `MemoryBufferRef(buffer->getBuffer(), "zigpart" + std::to_string(i))`,
  with the strings kept alive next to `buffers`. Output then cannot depend on the cache directory.
- Jump tables: number them per function (a counter in `FuncGen`) instead of by AIR index
  (`src/codegen/llvm/FuncGen.zig:1854-1860`), so the name survives any future order dependence of AIR.
- `sortModule`: give an unnamed constant that only a debug record mentions a place by first mention,
  by also walking `inst.getDbgRecordRange()` in the loop at `src/zig_llvm.cpp:719-725`.

Skip all three until a test asks for them.

## 4. Tests to add to `test/llvm_parts/run.sh`

```sh
# $1: label, $2: file to hash (relative to $tmp). The rest are options. Six builds, one hash.
same_file() {
    label=$1 file=$2
    shift 2
    count=$(for i in 1 2 3 4 5 6; do
        build "$@" "$dir/main.zig" && sha256sum <"$tmp/$file"
    done | sort -u | wc -l)
    if [ "$count" -eq 1 ]; then echo "ok   $label"; else
        echo "FAIL $label: $count different outputs in 6 runs"
        fail=1
    fi
}

# T1. What the optimizer is given. -femit-llvm-ir joins the parts (Compilation.joinLlvmParts) and O0
# changes nothing, so this is the joined, sorted module, with its type lines. Fails today on 2.4.
same_file "joined module before optimization" ir.ll \
    -ODebug -fstrip -fllvm-parts=8 --sema-threads=8 -femit-llvm-ir="$tmp/ir.ll"
# T2. The same with debug metadata: shows 2.6 as text, so a failure can be read with diff.
same_file "joined module before optimization, debug info" ir.ll \
    -ODebug -fno-strip -fllvm-parts=8 --sema-threads=8 -femit-llvm-ir="$tmp/ir.ll"
# T3. The optimized module, whole file. T1 passing and T3 failing would mean LLVM's optimizer.
same_file "optimized IR" ir.ll \
    -OReleaseFast -fstrip -fllvm-parts=8 --sema-threads=8 -femit-llvm-ir="$tmp/ir.ll"

# T4. The executable, in every mode of the table in doc/parallel-sema.md.
for mode in "-OReleaseFast -fstrip" "-OReleaseFast" "-OReleaseSafe -fstrip" \
    "-OReleaseFast -fstrip -fllvm-split=thin" "-OReleaseFast -fstrip -flto=full" \
    "-OReleaseFast -fstrip -flto=thin" "-ODebug -flto=thin"; do
    for threads in 1 8; do
        # shellcheck disable=SC2086
        same_file "$mode, 8 parts, threads=$threads: same bytes" exe $mode -fllvm-parts=8 --sema-threads=$threads
    done
done

# T5. 1 job = N jobs. --sema-threads must be left alone: given explicitly, 1 uses counters in made-up
# names and N uses hashes (doc/parallel-sema.md, difference 5).
one_job() {
    env -u ZIG_SEMA_THREADS "$zig" build-exe --zig-lib-dir "$lib" -fllvm -femit-bin="$tmp/exe" \
        -fllvm-parts=8 "$@" "$dir/main.zig" && sha256sum <"$tmp/exe"
}
for mode in "-ODebug" "-OReleaseFast -fstrip"; do
    # shellcheck disable=SC2086
    if [ "$(one_job -j1 $mode)" = "$(one_job -j9 $mode)" ]; then echo "ok   $mode: -j1 and -j9 give the same bytes"; else
        echo "FAIL $mode: -j1 and -j9 differ"
        fail=1
    fi
done
```

T6, a program that makes 2.4 and 2.6 near certain instead of likely, as `test/llvm_parts/shapes.zig`,
run through `same_file` in ReleaseFast and in Debug with debug info:

```zig
// 32 different types of one shape, each with a constant of equal bytes, spread over the parts.
fn Box(comptime tag: u32) type {
    return struct {
        p: [*]const u8,
        n: usize,
        const empty: @This() = .{ .p = "x", .n = 1 };
        var hits: u32 = tag; // 32 variables; same name below when declared in a function
        noinline fn get(b: *const @This()) usize {
            hits += 1;
            return b.n +% tag;
        }
    };
}
// Equal debug keys: same name, file, line and size, different values.
noinline fn tie(comptime tag: u8) u8 {
    const E = enum(u8) { a = tag, b = tag + 1 };
    const S = struct { var state: E = .a; };
    S.state = if (S.state == .a) .b else .a;
    return @intFromEnum(S.state);
}
pub fn main() void {
    var sum: usize = 0;
    inline for (0..32) |i| sum +%= Box(i).get(&Box(i).empty) + tie(@intCast(i * 2));
    @import("std").debug.print("{d}\n", .{sum});
}
```

[unverified] That this program fails today. It is built to: 32 constants of equal bytes whose types
are merged or not, 32 `S.state` variables with one fully qualified name, and 32 `E` at one source
position.

## 5. If a test still fails after the steps

Use the order T1, T3, T4. It splits the pipeline:

| T1 | T3 | T4 | Where the difference is made |
|---|---|---|---|
| fails | | | Zig's lowering or the join. `diff` two `ir.ll`: a differing function body is content from Zig (2.1 missed something); differing order or types is the join |
| ok | fails | | LLVM's optimizer, given equal input. Section 6, last row |
| ok | ok | fails | after optimization: the `.zigpart` names, `SplitModule`, a code generator, or the linker. Compare the `*.partN.o` files one by one |

For Debug with debug info, T2's `diff` names the metadata nodes that moved. If T2 passes and the
executable still differs, the difference is made after the module: compare the part objects with
`llvm-dwarfdump --debug-info`.

## 6. LLVM 23: what depends on order or names, and what is nondeterministic

Nothing below is random. Each item turns an arrival order in its *input* into a difference in its
output; given equal input it gives equal output.

| LLVM code | Sensitive to | Avoided by |
|---|---|---|
| `IRMover`: struct types merged by shape, first one wins (`llvm/lib/Linker/IRMover.cpp:228-237`, `:1670-1678`) | order of globals and functions in destination and source | step 1 (no named types), or step 2 |
| `IRMover`: lookup by name without the `.N` suffix (`:685-691`, `:754`) | type names | step 1 |
| `StructType::setName`: `.N` from a counter per context (`llvm/lib/IR/Type.cpp:658-671`) | order of type tables of all modules parsed into one context | step 1 |
| `ValueSymbolTable::makeUniqueName`: `.N` from a counter per symbol table (`llvm/lib/IR/ValueSymbolTable.cpp:58-64`) | order of clashes; this is where `.zigpart.N` comes from | an optimized module that is the same on every run |
| `ConstantMerge`, `MergeFunctions`, CSE (`llvm/lib/Transforms/IPO/ConstantMerge.cpp:145`, `llvm/lib/IR/Instruction.cpp:915-927`) | type identity | step 1 |
| `SplitModule`: `MD5(name) % N` (`llvm/lib/Transforms/Utils/SplitModule.cpp:219-237`) | symbol names | the same |
| Bitcode reader: use lists in function order (`llvm/lib/Bitcode/Reader/BitcodeReader.cpp:7263-7275`) | function order | `sortModule` plus the write-and-parse, already there |
| `DwarfDebug`: unit lists in list order (`llvm/lib/CodeGen/AsmPrinter/DwarfDebug.cpp:1300`, `:1513`) | list order | step 3 |
| Function import: modules in name order (`llvm/lib/Transforms/IPO/FunctionImport.cpp:374-382`) | module identifiers | fixed part names; step 5 for the directory |

Looked for and not found [read]: iteration over a pointer-keyed container that decides output, in
`SplitModule.cpp` (clusters are in insertion order in LLVM 23, `llvm/include/llvm/ADT/EquivalenceClasses.h:132`;
the `DenseMap` of cluster ids is only looked up), in `IRMover.cpp` (its maps are only looked up
outside assertions), and in `DwarfDebug` (`ProcessedSPNodes` is a `SmallSetVector`,
`llvm/lib/CodeGen/AsmPrinter/DwarfDebug.h:377`). No timestamps, process ids or random numbers reach an
ELF object: `ZigLLVMTargetMachineEmitToFile` uses the process id only for the time tracer's name
(`src/zig_llvm.cpp:286-290`).

[unverified] That the O3 pipeline has no pass whose result depends on the addresses of its objects.
LLVM treats that as a bug and has a build option to find it (`LLVM_ENABLE_REVERSE_ITERATION`,
`llvm/include/llvm/Support/ReverseIteration.h`). The evidence for this project: one-part builds are
identical run to run, although their heap is already shaped by timing (AstGen workers, the linker
thread). With several parts more threads shape the heap before the optimizer runs, so a
pointer-order bug that one part does not trigger could show. T1 passing with T3 failing is the sign.
The fix would then be in LLVM, or a narrower pipeline; nothing in this fork can sort it away.

## 7. Everything unverified, in one place

1. That type identity (2.4, 2.5) accounts for all of the release-mode differences. The mechanism is
   read; the amount is not measured. T1 before step 1 confirms or refutes it in six builds.
2. That the two ties (2.6) account for the Debug debug-info difference.
3. That lowering gives each function the same body on every run in release modes. The Debug check
   only proves it for what O0 looks at; attributes and flags that only the optimizer reads were
   checked by reading (lazy alignment is the one that depends on timing, and it is resolved late).
4. That every `InternPool.Key` kind has a stable identity (2.2).
5. That AIR instruction indices are stable for the jump table names (2.3).
6. That the thin link ignores the directory of its inputs (2.8).
7. That LLVM's optimizer is address-independent (section 6).
8. That the sketches compile, and that `shapes.zig` fails today.
9. `lowerType` caches a container's LLVM type by Zig type only (`src/codegen/llvm.zig:2894`, `:2942`),
   while integer fields lower differently for `.memory_access` and `.in_memory` where Zig's alignment
   is below LLVM's (`:2486-2490`). If a container is ever lowered with both, the first caller decides
   its body, in arrival order. I did not find a target and type where the two differ on x86_64.
