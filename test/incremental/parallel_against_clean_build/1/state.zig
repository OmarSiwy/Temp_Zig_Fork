pub const A = struct { x: u32 };
pub const B = struct { a: A };
pub const value: u32 = @compileError("no value");
