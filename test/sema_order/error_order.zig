// Issue #5, part 1: error integers and error-set order must not depend on which name is used first.
const first: anyerror = error.Zed;
const E = error{ Late, Early, Zed };
comptime {
    @compileLog(first);
    for (@typeInfo(E).error_set.error_names.?) |name| @compileLog(name);
    @compileLog(@intFromError(error.Late));
}
