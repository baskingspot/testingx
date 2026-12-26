//! Property and model-based tests: run a body on random inputs, then shrink a
//! failure to a short one.
//!
//! Every decision `Gen` makes is one integer, a choice. A run is its list of
//! choices, so replaying the list repeats the run, and shrinking edits the
//! list. Choice 0 is always the simplest: stop, the first enum value, the
//! number closest to zero.

const std = @import("std");
const assert = std.debug.assert;
const print = std.debug.print;
const Io = std.Io;
const Random = std.Random;
const testing = std.testing;
const Smith = testing.Smith;
const builtin = @import("builtin");

const Choices = std.ArrayList(u64);

/// Bounds the time spent on one failure. A slow body stops at a longer input.
const max_shrink_tries = 5000;

// ast-grep-ignore: public-struct-field-default -- options bag: call sites override one knob
pub const CheckOptions = struct {
    /// How many random inputs to try.
    runs: u32 = 1000,
};

/// Run `testOne` on `options.runs` random inputs. The first failure prints its
/// seed, is shrunk, prints the values `Gen` returned for the shrunk input, and
/// is returned.
///
/// The first run uses the runner's seed and each later run adds one, so
/// passing the printed seed as `--seed` repeats a failure on the first run.
///
/// `testOne` must depend only on `context` and `Gen`. A body that reads a clock
/// or keeps state between runs cannot be replayed, and the failure says so.
/// `error.SkipZigTest` skips the whole test.
///
/// A panic ends the process, so it is not shrunk. testingx's runner prints the
/// seed with it.
///
/// The test is also a fuzz test. After the random inputs it runs once on an
/// empty one, and under the built-in runner with `--fuzz` the fuzzer makes the
/// choices instead.
pub fn check(
    context: anytype,
    comptime testOne: fn (@TypeOf(context), *Gen) anyerror!void, // ziglint-ignore: Z023
    options: CheckOptions,
) anyerror!void {
    if (!builtin.fuzz) try checkRandom(context, testOne, options);

    // An ordinary run makes this call too, with one empty input: that is how
    // the build system learns which tests to fuzz.
    const Wrapper = struct {
        fn run(ctx: @TypeOf(context), smith: *Smith) anyerror!void {
            var gen: Gen = .init(.{ .fuzzer = smith });
            return testOne(ctx, &gen);
        }
    };
    return testing.fuzz(context, Wrapper.run, .{});
}

fn checkRandom(
    context: anytype,
    comptime testOne: fn (@TypeOf(context), *Gen) anyerror!void, // ziglint-ignore: Z023
    options: CheckOptions,
) anyerror!void {
    var choices: Choices = .empty;
    defer choices.deinit(testing.allocator);

    // The runner prints `random_seed` when a body panics or hangs.
    const first_seed = testing.random_seed;
    defer testing.random_seed = first_seed;

    for (0..options.runs) |run| {
        const seed = first_seed +% @as(u32, @intCast(run));
        testing.random_seed = seed;
        var prng: Random.DefaultPrng = .init(seed);
        choices.clearRetainingCapacity();
        var gen: Gen = .init(.{ .random = .{
            .rng = prng.random(),
            .choices = &choices,
        } });
        const err = errorOf(testOne(context, &gen)) orelse continue;
        if (err == error.SkipZigTest) return err;

        print("check: run {d} failed with error.{t} (seed: 0x{x})\n", .{ run + 1, err, seed });
        const replay: Replay(@TypeOf(context), testOne) = .{ .context = context, .expected = err };
        if (!try shrink(replay, &choices)) {
            print("check: replaying the run did not fail; " ++
                "the test depends on something other than Gen\n", .{});
            return err;
        }
        print("check: shrunk input:\n", .{});
        var shown: Gen = .{ .source = .{ .replay = choices.items }, .show = true };
        try testOne(context, &shown);
        return err;
    }
}

/// Turn an error into a value, so its return trace ends here and the trace of
/// the shrunk failure is the only one printed.
fn errorOf(result: anyerror!void) ?anyerror {
    return if (result) |_| null else |err| err;
}

/// Makes the random values for one run of a `check` body.
pub const Gen = struct {
    source: Source,
    /// Print each value as it is returned.
    show: bool,

    const Source = union(enum) {
        random: struct { rng: Random, choices: *Choices },
        /// What is left to replay. Past the end, every choice is 0.
        replay: []const u64,
        fuzzer: *Smith,
    };

    fn init(source: Source) Gen {
        return .{ .source = source, .show = false };
    }

    /// Any value of `T`. Numbers favor small values and the ends of their
    /// range. Supports integers up to 64 bits, floats, bools, enums, optionals,
    /// arrays, structs, and tagged unions of these. A float is any bit pattern,
    /// NaN and infinity included.
    pub noinline fn value(gen: *Gen, T: type) T {
        const result = gen.make(T, callSite(@returnAddress()));
        gen.showValue(result);
        return result;
    }

    /// An integer in `at_least..at_most`, both ends included.
    pub noinline fn intRangeAtMost(gen: *Gen, T: type, at_least: T, at_most: T) T {
        const result = gen.int(T, at_least, at_most, callSite(@returnAddress()));
        gen.showValue(result);
        return result;
    }

    /// An index into something of length `len`, which must not be 0.
    pub noinline fn index(gen: *Gen, len: usize) usize {
        assert(len > 0);
        const result: usize = @intCast(gen.choose(len - 1, .even, callSite(@returnAddress())));
        gen.showValue(result);
        return result;
    }

    /// Fill the front of `buffer` with random values and return that part. Its
    /// length is random, from 0 to `buffer.len`.
    pub noinline fn slice(gen: *Gen, T: type, buffer: []T) []T {
        const site = callSite(@returnAddress());
        const target = switch (gen.source) {
            .random => |random| draw(random.rng, buffer.len),
            else => 0,
        };
        var len: usize = 0;
        // One choice to go on and then the item, so shrinking can delete an
        // item whole. A length up front would tie every item to it.
        while (len < buffer.len and gen.goOn(len < target, site)) : (len += 1) {
            buffer[len] = gen.make(T, site +% 1);
        }
        const result = buffer[0..len];
        gen.showValue(result);
        return result;
    }

    /// The condition of a loop with a random number of steps, 31 on average:
    /// `while (gen.more()) { ... }`. Prefer it to a random count, because
    /// shrinking can then delete a step whole.
    pub noinline fn more(gen: *Gen) bool {
        const go_on = switch (gen.source) {
            .random => |random| random.rng.uintLessThan(u8, 32) != 0,
            else => false,
        };
        return gen.goOn(go_on, callSite(@returnAddress()));
    }

    fn make(gen: *Gen, T: type, site: u32) T {
        switch (@typeInfo(T)) {
            .void => return {},
            .bool => return gen.choose(1, .even, site) == 1,
            .int => return gen.int(T, std.math.minInt(T), std.math.maxInt(T), site),
            .float => {
                const Bits = @Int(.unsigned, @bitSizeOf(T));
                return @bitCast(gen.make(Bits, site));
            },
            .@"enum" => {
                const values = comptime std.enums.values(T);
                return values[@intCast(gen.choose(values.len - 1, .even, site))];
            },
            .optional => |optional| {
                if (gen.choose(1, .even, site) == 0) return null;
                return gen.make(optional.child, site +% 1);
            },
            .array => |array| {
                var result: T = undefined;
                for (&result) |*item| item.* = gen.make(array.child, site +% 1);
                return result;
            },
            .@"struct" => {
                var result: T = undefined;
                inline for (@typeInfo(T).@"struct".field_names, 1..) |name, offset| {
                    @field(result, name) = gen.make(@FieldType(T, name), site +% @as(u32, offset));
                }
                return result;
            },
            .@"union" => switch (gen.make(std.meta.Tag(T), site)) {
                inline else => |tag| {
                    const Payload = @FieldType(T, @tagName(tag));
                    return @unionInit(T, @tagName(tag), gen.make(Payload, site +% 1));
                },
            },
            else => @compileError("Gen cannot make a " ++ @typeName(T)),
        }
    }

    /// Choices count away from the number in the range closest to zero, taking
    /// each side in turn: 0, -1, 1, -2, 2, and then whichever side is left.
    fn int(gen: *Gen, T: type, at_least: T, at_most: T, site: u32) T {
        if (@bitSizeOf(T) > 64) @compileError("Gen makes integers up to 64 bits");
        assert(at_least <= at_most);
        const origin: i128 = std.math.clamp(0, at_least, at_most);
        const below: u64 = @intCast(origin - at_least);
        const above: u64 = @intCast(at_most - origin);
        const both = @min(below, above);

        const choice = gen.choose(below + above, .weighted, site);
        const distance = if (choice <= 2 * both) choice / 2 + choice % 2 else choice - both;
        const negative = if (choice <= 2 * both) choice % 2 == 1 else below > above;
        return @intCast(if (negative) origin - distance else origin + distance);
    }

    const Spread = enum { even, weighted };

    /// One choice in `0..max`, both ends included.
    fn choose(gen: *Gen, max: u64, spread: Spread, site: u32) u64 {
        switch (gen.source) {
            .random => |random| {
                const choice = switch (spread) {
                    .even => random.rng.uintAtMost(u64, max),
                    .weighted => draw(random.rng, max),
                };
                return gen.record(choice);
            },
            .replay => return @min(gen.next(), max),
            .fuzzer => |smith| return smith.valueRangeAtMostWithHash(u64, 0, max, site),
        }
    }

    /// `go_on` decides a random run. The other sources decide for themselves.
    fn goOn(gen: *Gen, go_on: bool, site: u32) bool {
        return switch (gen.source) {
            .random => gen.record(@intFromBool(go_on)) != 0,
            .replay => gen.next() != 0,
            .fuzzer => |smith| !smith.eosWeightedSimpleWithHash(31, 1, site),
        };
    }

    fn record(gen: *Gen, choice: u64) u64 {
        gen.source.random.choices.append(testing.allocator, choice) catch @panic("OOM");
        return choice;
    }

    fn next(gen: *Gen) u64 {
        const left = gen.source.replay;
        if (left.len == 0) return 0;
        gen.source.replay = left[1..];
        return left[0];
    }

    fn showValue(gen: *const Gen, result: anytype) void {
        if (!gen.show) return;
        if (@TypeOf(result) == []u8) {
            print("    \"{f}\"\n", .{std.zig.fmtString(result)});
        } else {
            print("    {any}\n", .{result});
        }
    }

    /// The fuzzer learns per call site, so each needs its own number.
    fn callSite(return_address: usize) u32 {
        return @truncate(std.hash.int(return_address));
    }
};

/// Uniform numbers rarely hit the values that break code, so a quarter are
/// small and an eighth sit at the ends.
fn draw(rng: Random, max: u64) u64 {
    return switch (rng.uintLessThan(u8, 8)) {
        0 => max -| rng.uintLessThan(u8, 2),
        1, 2 => rng.uintAtMost(u64, max >> rng.int(u6)),
        else => rng.uintAtMost(u64, max),
    };
}

fn Replay(Context: type, comptime testOne: fn (Context, *Gen) anyerror!void) type {
    return struct {
        const Self = @This();

        context: Context,
        expected: anyerror,

        /// How many choices the run used, if it failed the same way.
        fn fails(replay: Self, choices: []const u64) ?usize {
            var gen: Gen = .init(.{ .replay = choices });
            const err = errorOf(testOne(replay.context, &gen)) orelse return null;
            return if (err == replay.expected) choices.len - gen.source.replay.len else null;
        }
    };
}

/// Edit `choices` down while the run still fails: delete stretches of them,
/// then lower each one. Returns false when `choices` does not fail at all.
fn shrink(replay: anytype, choices: *Choices) !bool {
    // `testing.expectEqual` prints each time it fails, thousands of times here.
    const unmuted = swapStderr(&.{ .drain = discard });
    defer _ = swapStderr(unmuted);

    choices.items.len = replay.fails(choices.items) orelse return false;
    const scratch = try testing.allocator.alloc(u64, choices.items.len);
    defer testing.allocator.free(scratch);

    var tries: usize = 0;
    var progress = true;
    while (progress) {
        progress = false;

        // Halve while large, then try every size: a step is a few choices
        // long, and only deleting exactly that many removes it cleanly.
        var size = choices.items.len;
        while (size > 0) : (size = if (size > 16) size / 2 else size - 1) {
            var start: usize = 0;
            while (start + size <= choices.items.len) {
                if (tries == max_shrink_tries) return true;
                tries += 1;
                const candidate = scratch[0 .. choices.items.len - size];
                @memcpy(candidate[0..start], choices.items[0..start]);
                @memcpy(candidate[start..], choices.items[start + size ..]);
                if (replay.fails(candidate)) |used| {
                    @memcpy(choices.items[0..used], candidate[0..used]);
                    choices.items.len = used;
                    progress = true;
                } else start += 1;
            }
        }

        // Binary search for the lowest value that still fails.
        var i: usize = 0;
        while (i < choices.items.len) : (i += 1) {
            var low: u64 = 0;
            // The first guess is 0, the simplest value and often enough.
            var guess: u64 = 0;
            while (i < choices.items.len and low < choices.items[i]) {
                if (tries == max_shrink_tries) return true;
                tries += 1;
                const failing = choices.items[i];
                choices.items[i] = guess;
                if (replay.fails(choices.items)) |used| {
                    choices.items.len = used;
                    progress = true;
                } else {
                    choices.items[i] = failing;
                    low = guess + 1;
                }
                if (i < choices.items.len) guess = low + (choices.items[i] -| low) / 2;
            }
        }
    }
    return true;
}

fn discard(writer: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
    writer.end = 0;
    return Io.Writer.countSplat(data, splat);
}

/// Swap what stderr writes go through, and return the old one.
fn swapStderr(vtable: *const Io.Writer.VTable) *const Io.Writer.VTable {
    const stderr = std.debug.lockStderr(&.{});
    defer std.debug.unlockStderr();
    const writer = &stderr.file_writer.interface;
    defer writer.vtable = vtable;
    return writer.vtable;
}

test "integers stay in range, reach both ends, and start nearest zero" {
    inline for (.{
        .{ i8, -3, 5, 0 },
        .{ i8, -5, 3, 0 },
        .{ i8, -9, -6, -6 },
        .{ u8, 250, 255, 250 },
        .{ i64, std.math.minInt(i64), std.math.maxInt(i64), 0 },
        .{ u64, 0, std.math.maxInt(u64), 0 },
        .{ u8, 7, 7, 7 },
    }) |case| {
        const T, const low, const high, const simplest = case;
        var choices: Choices = .empty;
        defer choices.deinit(testing.allocator);
        var prng: Random.DefaultPrng = .init(1);
        var gen: Gen = .init(.{ .random = .{ .rng = prng.random(), .choices = &choices } });
        var lowest: T = high;
        var highest: T = low;
        for (0..1000) |_| {
            const n = gen.intRangeAtMost(T, low, high);
            try testing.expect(n >= low and n <= high);
            lowest = @min(lowest, n);
            highest = @max(highest, n);
        }
        try testing.expectEqual(low, lowest);
        try testing.expectEqual(high, highest);

        var empty: Gen = .init(.{ .replay = &.{} });
        try testing.expectEqual(simplest, empty.intRangeAtMost(T, low, high));
    }
}

test "every choice of a signed range is a different number" {
    var seen: [9]bool = @splat(false);
    for (0..seen.len) |choice| {
        var gen: Gen = .init(.{ .replay = &.{choice} });
        const n = gen.intRangeAtMost(i8, -6, 2);
        seen[@intCast(@as(i16, n) + 6)] = true;
    }
    try testing.expectEqual(@as([9]bool, @splat(true)), seen);
}

const Everything = struct {
    int: i32,
    flag: bool,
    ratio: f64,
    maybe: ?u8,
    pair: [2]u16,
    op: union(enum) { push: u8, pop, move: struct { from: u4, to: u4 } },
};

fn drawEverything(gen: *Gen) struct { Everything, usize, usize } {
    const all = gen.value(Everything);
    var buffer: [40]u8 = undefined;
    const len = gen.slice(u8, &buffer).len;
    var steps: usize = 0;
    while (gen.more()) steps += 1;
    return .{ all, len, steps };
}

test "a replay repeats the run" {
    for (0..100) |seed| {
        var choices: Choices = .empty;
        defer choices.deinit(testing.allocator);
        var prng: Random.DefaultPrng = .init(seed);
        var random: Gen = .init(.{ .random = .{
            .rng = prng.random(),
            .choices = &choices,
        } });
        const first = drawEverything(&random);
        var replay: Gen = .init(.{ .replay = choices.items });
        const second = drawEverything(&replay);
        // Text, because a NaN is not equal to itself.
        var first_text: [512]u8 = undefined;
        var second_text: [512]u8 = undefined;
        try testing.expectEqualStrings(
            try std.mem.print(&first_text, "{any}", .{first}),
            try std.mem.print(&second_text, "{any}", .{second}),
        );
        try testing.expectEqual(0, replay.source.replay.len);
    }
}

test "Gen reads the fuzzer's input" {
    const Op = union(enum) { push: u8, pop };
    const go_on = "\x00";
    const stop = "\x01";
    const push = "\x00\x00\x00\x00\x00\x00\x00\x00";
    const pop = "\x01\x00\x00\x00\x00\x00\x00\x00";
    const seven = "\x07\x00\x00\x00\x00\x00\x00\x00";
    var smith: Smith = .{ .in = go_on ++ push ++ seven ++ go_on ++ pop ++ stop };
    var gen: Gen = .init(.{ .fuzzer = &smith });

    try testing.expect(gen.more());
    try testing.expectEqual(Op{ .push = 7 }, gen.value(Op));
    try testing.expect(gen.more());
    try testing.expectEqual(Op.pop, gen.value(Op));
    try testing.expect(!gen.more());
    try testing.expectEqual(0, smith.in.?.len);
}

test "check runs the body as often as asked, and once on an empty input" {
    var runs: u32 = 0;
    try check(&runs, struct {
        fn testOne(count: *u32, _: *Gen) anyerror!void {
            count.* += 1;
        }
    }.testOne, .{ .runs = 7 });
    try testing.expectEqual(8, runs);
}
