//! Module-level assembly makes `-fllvm-parts` compile the program as one module (issue #9): one block
//! here refers to a symbol that is local to the other.
const std = @import("std");

comptime {
    asm (
        \\.data
        \\llvm_parts_local:
        \\.long 42
        \\.text
    );
}
comptime {
    asm (
        \\.globl llvm_parts_asm
        \\.set llvm_parts_asm, llvm_parts_local
    );
}
extern var llvm_parts_asm: c_int;

noinline fn read() c_int {
    return llvm_parts_asm;
}

pub fn main() void {
    std.debug.print("asm {d}\n", .{read()});
}
