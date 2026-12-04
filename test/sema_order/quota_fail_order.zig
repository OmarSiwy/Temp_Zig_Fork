// Issue #5, part 3: the order the baseline rejects ("evaluation exceeded 1000 backwards branches").
fn spin(comptime n: u32) void {
    comptime var i: u32 = 0;
    inline while (i < n) : (i += 1) {}
}
fn a() void {
    @setEvalBranchQuota(10_000);
    spin(5000);
}
fn b() void {
    spin(5000); // default quota is 1000
}
export fn entry_a() void {
    a();
}
export fn entry_b() void {
    b();
}
