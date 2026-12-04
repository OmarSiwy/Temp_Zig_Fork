// Issue #5, part 3: quotas must propagate through instance-to-instance calls (order the baseline rejects).
fn inner(comptime n: u32) void {
    comptime var i: u32 = 0;
    inline while (i < n) : (i += 1) {}
}
fn outer(comptime n: u32) void {
    inner(n);
}
fn a() void {
    @setEvalBranchQuota(10_000);
    outer(5000);
}
fn b() void {
    outer(5000);
}
export fn entry_a() void {
    a();
}
export fn entry_b() void {
    b();
}
