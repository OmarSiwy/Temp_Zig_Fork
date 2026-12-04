//! The other half of `dyn.zig`.

/// Not the one of libc: this one adds 100.
export fn atoi(text: [*:0]const u8) c_int {
    return 100 + @as(c_int, text[0] - '0');
}

fn plusOne(x: u32) u32 {
    return x + 1;
}

fn plusTwo(x: u32) u32 {
    return x + 2;
}

/// Addresses in data, which a PIE relocates when it is loaded.
pub const table = [_]*const fn (u32) u32{ &plusOne, &plusTwo };
