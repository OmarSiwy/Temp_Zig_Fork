// Issue #5, part 2: global assembly is emitted in source order.
comptime {
    asm (".section .mysec,\"a\"");
}
comptime {
    asm (".long 1");
}
export fn main_entry() void {}
