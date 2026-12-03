//! A file with AstGen errors, whose dropped declarations leave `switch` instructions without a payload.
//! Seeding error names (issue #5) once read those and crashed the compiler.

export fn a() void {
    switch (0) {
        else => |*_| {},
    }
}

export fn b() void {
    if (0) |*_| {} else |err| switch (err) {}
}

export fn c(x: anyerror) u8 {
    return switch (x) {
        error.OnlyInAProng => 1,
        else => 2,
    };
}
