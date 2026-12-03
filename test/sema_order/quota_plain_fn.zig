//! A function that is not a generic instance starts with the default branch quota, whichever thread
//! created it (issue #5). It once started with whatever that thread's intern pool began with.

export fn entry() void {
    @setEvalBranchQuota(1001);
    comptime var i = 0;
    inline while (i < 1003) : (i += 1) {}
}
