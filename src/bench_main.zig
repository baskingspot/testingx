//! Generated into each consumer's bench executable by `addBench` in
//! build.zig. The suite root is injected as the `bench_root` import and
//! must expose `pub fn benchmarkMain(b: *testingx.B) !void`.

const std = @import("std");

const root = @import("bench_root");
const testingx = @import("testingx");

pub const panic = testingx.benchPanic;

pub fn main(init: std.process.Init) !u8 {
    return testingx.benchMain(root, init);
}
