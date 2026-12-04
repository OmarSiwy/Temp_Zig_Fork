# 6. The automatic thread count

## The idea

At first, `--sema-threads` defaulted to 1. You had to ask for threads. Commit `128b48f5f6` changed the
default to "`-j` minus one, at most 8". `-j` itself defaults to the number of CPUs. So on an 8-core
16-thread machine the default is 8 analysis threads; on a 4-thread laptop, 3; on a 2-CPU machine, 1.

Why minus one: the linker keeps one thread id for the whole update (chapter 2), and `semaWorkerCount`
needs `-j` of at least 3 to start two workers. Why at most 8: `doc/parallel-sema.md` and the comment
on `autoSemaThreads` say analysis of the compiler itself gets no faster past 8 threads
(`doc/remaining-gaps.md` 4.4: 3.5x at 8, 2.5 s at 16).

## The code

```zig
// src/main.zig:5169ff
/// The default of `--sema-threads`: one id is left for the linker, and past 8 threads the
/// compiler's own analysis gets no faster (doc/parallel-sema.md).
fn autoSemaThreads(thread_limit: usize) u32 {
    return @intCast(@max(1, @min(8, thread_limit -| 1)));
}
```

`buildOutputType` (the code behind `zig build-exe`, `build-lib`, `build-obj`, `test`, `run`) tracks
whether the count was given:

```zig
// src/main.zig, buildOutputType
    var sema_config: Zcu.SemaParallel.Config = .{};
    // Without `--sema-threads` or `ZIG_SEMA_THREADS`, the thread count follows `-j`.
    var sema_threads_set = false;
    ...
    if (environ_map.get("ZIG_SEMA_THREADS")) |str| {
        sema_config.threads = std.fmt.parseUnsigned(u32, str, 10) catch 1;
        if (sema_config.threads < 1) sema_config.threads = 1;
        sema_threads_set = true;
    }
    ...
                    } else if (mem.cutPrefix(u8, arg, "--sema-threads=")) |str| {
                        sema_config.threads = ...;
                        sema_threads_set = true;
```

and after `-j` is known:

```zig
// src/main.zig:3626-3640
    const thread_limit = @min(
        // With `ZIG_SEMA_THREADS` and no `-j`, allow at least one id per analysis thread plus
        // the linker's, so that test harnesses actually exercise the workers (#10).
        @max(n_jobs orelse cpus: {
            const cpus = std.Thread.getCpuCount() catch 1;
            break :cpus if (sema_config.threads > 1) @max(cpus, sema_config.threads + 1) else cpus;
        }, 1),
        std.math.maxInt(Zcu.PerThread.IdBacking),
    );
    try setThreadLimit(arena, thread_limit);
    if (!sema_threads_set) {
        sema_config.threads = autoSemaThreads(thread_limit);
        sema_config.order_independent = true;
    }
```

The same default applies when `zig build` compiles the build script itself (`jitCmdInner`):

```zig
// src/main.zig, jitCmdInner
            .sema_config = if (semaThreadsFromEnv(environ_map)) |n|
                .{ .threads = n }
            else
                .{ .threads = autoSemaThreads(thread_limit), .order_independent = true },
```

The compiles that `zig build` starts for your project are separate `zig build-exe` processes, so they
get the default through `buildOutputType`.

`ZIG_SEMA_THREADS=N` exists so test harnesses can turn threads on or off for every compile without
changing command lines. `ZIG_SEMA_THREADS=1` turns them off everywhere, including under `zig build`.

## Why the rules follow "not set explicitly", not "more than one thread"

This is the subtle part.

Before commit `9968b44fa6`, the order-independent rules of chapter 4 were on only when the real thread
count was above 1:

```diff
// src/Zcu/SemaParallel.zig:358
-        s.order_independent = config.threads > 1 or config.order != .default;
+        s.order_independent = config.order_independent or config.threads > 1 or config.order != .default;
```

Combine that with an automatic count. On an 8-CPU machine the count is 8, so the rules are on. On a
2-CPU CI runner the count is `min(8, 2 - 1) = 1`, so the rules are off. Now take the branch quota
example from chapter 4 (`test/sema_order/quota.zig`) in its failing declaration order:

| Host | Auto threads | Rules | Result |
|---|---|---|---|
| 8 CPUs | 8 | on (quota failure retried) | compiles |
| 2 CPUs | 1 | off (stock rule) | "evaluation exceeded 1000 backwards branches" |

The same source compiles on your desktop and fails in CI. `@typeName` also gives `f__struct_2` on one
host and `f__struct_<hash>` on the other, and `@errorFromInt` accepts an integer on one and rejects it
on the other. The commit message:

> They used to follow 'more than one thread', and the automatic count is one on a host with one or
> two CPUs, so the same source could compile on one machine and fail on another (@errorFromInt,
> branch quotas) or get other @typeName results. Now only an explicit --sema-threads=1 or
> ZIG_SEMA_THREADS=1 gives stock Zig's behavior. Found by the upstream research
> (doc/upstream-progress.md).

`doc/upstream-progress.md` section 3, risk 1, is where it was found: "Results depend on the host's core
count... Upstream's objection to Bun's fork was exactly results that vary with analysis order; here
they vary with the machine."

The running example, `zig build-exe main.zig` with no thread flags, on two machines, before and after
that commit:

| | 2-CPU host | 16-thread host |
|---|---|---|
| `thread_limit` (`-j` default) | 2 | 16 |
| `autoSemaThreads` | `max(1, min(8, 2 - 1))` = 1 | `min(8, 16 - 1)` = 8 |
| Workers actually started (`semaWorkerCount`) | 1 (`-j` below 3) | up to 8, if the backend generates code on its own thread; with LLVM and one part, 1 |
| `order_independent` before `9968b44fa6` | false (`threads > 1` is false) | true |
| `@typeName(struct { x: u8 })` before | `main.second__struct_N` | `main.second__struct_<16 hex>` |
| `order_independent` now | true (count was automatic) | true |
| `@typeName(struct { x: u8 })` now | `main.second__struct_<16 hex>` | the same |

Note the third row: even on the big host, a build might run on one thread (for example LLVM with
`-fllvm-parts=1`), yet the rules are on. They follow how the count was *chosen*, not how many threads
end up running.

So now there are three cases:

| How the count was chosen | Threads | `order_independent` |
|---|---|---|
| automatic (no flag, no env var) | 1 to 8 | **on** |
| explicit `--sema-threads=1` or `ZIG_SEMA_THREADS=1` | 1 | off: exactly stock Zig |
| explicit N > 1 | N | on |

With the automatic count, the rules (hash names, seeded error names, quota retry, sorted output,
dropping comptime AIR) run even when only one thread analyzes. They are not needed for correctness
there, but they keep the result the same as on a many-core host.

## The cache had to learn about this

Zig caches build results keyed by a hash of the options. Commit `5c357fbed2` found that the new
options were not in that hash: a `zig test` with `ZIG_SEMA_THREADS=8` after one without it was a cache
hit, returned the one-thread output, and analyzed nothing. Since names differ between the modes, that
is wrong output, not just a missed test. The options are now hashed, but only when not at the
default, so a stock-equivalent build keeps upstream's hash:

```zig
// src/Compilation.zig:1977-1996
            const sema_config = options.sema_config;
            if (sema_config.threads > 1 or sema_config.order_independent or sema_config.order != .default or
                sema_config.defer_every != 0 or sema_config.reproducible != null or
                sema_config.name_hash_seed != 0)
            {
                ...
                cache.hash.addBytes("sema");
                cache.hash.add(sema_config.threads);
                cache.hash.add(sema_config.order_independent);
                ...
            }
```

The `order_independent` line was added by `9968b44fa6`, for the case "auto count of 1, rules on"
versus "explicit 1, rules off": same thread count, different output.

## Open problems

- **Oversubscription under `zig build`** (`doc/remaining-gaps.md` 4.1). `zig build` already runs many
  compiles at once. Each now also starts up to 8 analysis threads. One reported project has 38 module
  roots. The planned fix is a shared budget (upstream issue #20274, the `jobserver` branch).
- **Whether to keep the behavior changes at all** (gap 3.9): an alternative is per-parent counters in
  source order for `@typeName`, so the default would match stock Zig. Not decided.
