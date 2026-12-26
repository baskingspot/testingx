//! Fixtures for `testingx.check`: every test here fails on purpose, and the
//! build checks what each one prints.

const std = @import("std");
const testing = std.testing;

const testingx = @import("testingx");
const Gen = testingx.Gen;

test "unsorted" {
    try testingx.check({}, expectSorted, .{});
}

/// Fails through `expectEqual`, which prints: only the shrunk run may.
fn expectSorted(_: void, gen: *Gen) anyerror!void {
    var buffer: [32]u8 = undefined;
    const input = gen.slice(u8, &buffer);
    try testing.expectEqual(true, std.sort.isSorted(u8, input, {}, std.sort.asc(u8)));
}

test "stack" {
    try testingx.check({}, expectStack, .{});
}

/// A model-based test of a stack that loses its third item.
fn expectStack(_: void, gen: *Gen) anyerror!void {
    const Op = union(enum) { push: u8, pop };
    var real: [64]u8 = undefined;
    var model: [64]u8 = undefined;
    var len: usize = 0;
    while (gen.more()) switch (gen.value(Op)) {
        .push => |item| {
            if (len == model.len) continue;
            real[len] = if (len == 2) 0 else item;
            model[len] = item;
            len += 1;
        },
        .pop => {
            if (len == 0) continue;
            len -= 1;
            if (real[len] != model[len]) return error.WrongItem;
        },
    };
}

test "panics" {
    try testingx.check({}, panicOnLarge, .{});
}

fn panicOnLarge(_: void, gen: *Gen) anyerror!void {
    var buffer: [4]u8 = undefined;
    const n = gen.value(u8);
    const items = gen.slice(u8, &buffer);
    std.debug.print("the body prints {d}\n", .{n});
    if (n > 200 and items.len == 2) @panic("too large");
}

test "segfaults" {
    try testingx.check({}, segfaultOnLarge, .{});
}

fn segfaultOnLarge(_: void, gen: *Gen) anyerror!void {
    if (gen.intRangeAtMost(u32, 0, 1000) < 900) return;
    const address: *const volatile usize = &unmapped;
    _ = @as(*const volatile u8, @ptrFromInt(address.*)).*;
}

const unmapped: usize = 8;

test "panics while shrinking" {
    try testingx.check({}, panicOnSmall, .{});
}

/// The first failure is an error. Shrinking then reaches the panic.
fn panicOnSmall(_: void, gen: *Gen) anyerror!void {
    const n = gen.intRangeAtMost(u32, 0, 1_000_000);
    if (n > 1000) return error.TooLarge;
    if (n == 0) @panic("zero");
}

test "keeps state" {
    var runs: u32 = 0;
    try testingx.check(&runs, failThirdRun, .{});
}

fn failThirdRun(runs: *u32, _: *Gen) anyerror!void {
    runs.* += 1;
    std.debug.print("the body prints {d}\n", .{runs.*});
    if (runs.* == 3) return error.ThirdRun;
}

test "skips" {
    try testingx.check({}, skip, .{});
}

fn skip(_: void, _: *Gen) anyerror!void {
    return error.SkipZigTest;
}
