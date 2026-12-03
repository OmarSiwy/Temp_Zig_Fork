//! The shared library that `dyn.zig` is linked against, for `run.sh` (fork issue #12, E6).

export var lib_counter: c_int = 40;

/// Thread-local in a shared library: the general-dynamic model, a pair of GOT entries.
threadlocal var calls: c_int = 0;

export fn lib_add(a: c_int, b: c_int) c_int {
    calls += 1;
    return a + b + calls - 1;
}

/// `dyn.zig` has its own, which wins.
export fn atoi(text: [*:0]const u8) c_int {
    _ = text;
    return -1;
}
