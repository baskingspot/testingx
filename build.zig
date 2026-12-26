const std = @import("std");

pub const BenchOptions = struct {
    name: []const u8 = "bench",
    module: *std.Build.Module,
    root_source_file: std.Build.LazyPath,
    /// Extra imports for the suite root and the files it reaches. Bench files
    /// that `@import` the consuming package's module need it here: the suite
    /// module is created for them, not shared with the rest of the build.
    ///
    /// Zig keeps each imported module's own optimize mode. Pass a module built
    /// with `.fast` (or `.optimize = null` to inherit), not a `debug`
    /// module shared with unit tests.
    imports: []const std.Build.Module.Import = &.{},
    target: ?std.Build.ResolvedTarget = null,
    /// Benchmarks in Debug are noise; the default matches the Go ecosystem's
    /// expectation that benchmarks run optimized.
    optimize: std.builtin.OptimizeMode = .fast,
};

/// Build the benchmark executable for a suite: a generated main that calls
/// `benchmarkMain` in the suite root. The suite root is the file that
/// declares the suite; it imports `testingx` like any other module.
/// Use this for `bench-bin`-style steps: install for perf, disassembly.
pub fn addBenchExe(b: *std.Build, options: BenchOptions) *std.Build.Step.Compile {
    const target = options.target orelse b.graph.host;

    const suite_module = b.createModule(.{
        .root_source_file = options.root_source_file,
        .target = target,
        .optimize = options.optimize,
        .imports = options.imports,
    });
    suite_module.addImport("testingx", options.module);

    const write_files = b.addWriteFiles();
    const main_source = write_files.add("bench-main.zig", @embedFile("src/bench_main.zig"));

    const exe = b.addExecutable(.{
        .name = options.name,
        .root_module = b.createModule(.{
            .root_source_file = main_source,
            .target = target,
            .optimize = options.optimize,
        }),
    });
    exe.root_module.addImport("testingx", options.module);
    exe.root_module.addImport("bench_root", suite_module);
    return exe;
}

/// Create the run step for a benchmark suite: `zig build bench`.
/// Pass flags to the binary after `--`, e.g. `zig build bench -- --benchtime=10x`.
pub fn addBench(b: *std.Build, options: BenchOptions) *std.Build.Step.Run {
    return b.addRunArtifact(addBenchExe(b, options));
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const mod = b.addModule("testingx", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });

    // Self-host: the library's own tests run through our own runner.
    const tests = b.addTest(.{
        .root_module = mod,
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    });
    const run_tests = b.addRunArtifact(tests);
    run_tests.has_side_effects = true; // always run tests
    run_tests.addPassthruArgs();

    const test_step = b.step("test", "Run unit tests and runner checks");
    test_step.dependOn(&run_tests.step);

    // The runner's own tests run under the default runner.
    const runner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/runner.zig"),
            .target = target,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(runner_tests).step);

    // Fixtures run through our runner; the checks pin exact output and exit codes.
    const fixtures = b.addTest(.{
        .name = "fixtures",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fixtures.zig"),
            .target = target,
            .imports = &.{.{ .name = "testingx", .module = mod }},
        }),
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    });
    addFixtureChecks(b, test_step, fixtures);

    addCheckChecks(b, test_step, b.addTest(.{
        .name = "check-fixtures",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/check.zig"),
            .target = target,
            .imports = &.{.{ .name = "testingx", .module = mod }},
        }),
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    }));

    // A fuzz-only root: it imports testingx for `fuzzBytes` and nothing else.
    // Running it through our runner replays the corpus and the empty smoke
    // input.
    const fuzz_bytes_module = b.createModule(.{
        .root_source_file = b.path("tests/fuzz_bytes.zig"),
        .target = target,
        .imports = &.{.{ .name = "testingx", .module = mod }},
    });
    const fuzz_bytes_tests = b.addTest(.{
        .name = "fuzz-bytes",
        .root_module = fuzz_bytes_module,
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    });
    const run_fuzz_bytes = b.addRunArtifact(fuzz_bytes_tests);
    run_fuzz_bytes.has_side_effects = true;
    test_step.dependOn(&run_fuzz_bytes.step);

    // The same root under the built-in runner. Fuzzing needs the server
    // protocol and LLVM coverage counters, so this artifact is the only one
    // that speaks them. Pass a budget: `zig build fuzz --fuzz=100K`.
    const fuzz_bytes_builtin = b.addTest(.{
        .name = "fuzz-bytes-builtin",
        .root_module = fuzz_bytes_module,
        .use_llvm = true,
    });
    const run_fuzz_bytes_builtin = b.addRunArtifact(fuzz_bytes_builtin);
    const fuzz_step = b.step("fuzz", "Fuzz fuzzBytes with the built-in runner: --fuzz=N");
    fuzz_step.dependOn(&run_fuzz_bytes_builtin.step);

    // Expected-fail probe: mutation must reach a target the corpus cannot.
    // Run `zig build fuzz-probe --fuzz=200K`; the step fails by design. It is
    // not part of `just ci`.
    const fuzz_probe = b.addTest(.{
        .name = "fuzz-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz_probe.zig"),
            .target = target,
            .imports = &.{.{ .name = "testingx", .module = mod }},
        }),
        .use_llvm = true,
    });
    const run_fuzz_probe = b.addRunArtifact(fuzz_probe);
    const fuzz_probe_step = b.step("fuzz-probe", "Expected-fail mutation probe: --fuzz=200K");
    fuzz_probe_step.dependOn(&run_fuzz_probe.step);

    const timeout_fixture = b.addTest(.{
        .name = "timeout-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/timeout.zig"),
            .target = target,
        }),
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    });
    const timeout_check = addRunnerCheck(b, test_step, timeout_fixture, 1);
    timeout_check.addArg("--timeout=1ms");
    timeout_check.expectStdErrMatch(
        "testingx: timeout after 1ms, stuck in test \"timeout demonstration\"",
    );

    const flaky_fixture = b.addTest(.{
        .name = "flaky-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/flaky.zig"),
            .target = target,
        }),
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    });
    const flaky_check = addRunnerCheck(b, test_step, flaky_fixture, 0);
    flaky_check.addArg("--rerun-fails=2");
    flaky_check.expectStdErrMatch("--- FAIL: flaky demonstration (");
    flaky_check.expectStdErrMatch("1 flaky");
    flaky_check.expectStdErrMatch("testingx: flaky: flaky demonstration");
    flaky_check.expectStdErrMatch("ALL TESTS PASSED");

    // Retries do not rescue a test that fails every attempt.
    const rerun_still_fails = addRunnerCheck(b, test_step, fixtures, 1);
    rerun_still_fails.addArg("--rerun-fails=2");
    rerun_still_fails.addArg("--filter=intentional failure");
    rerun_still_fails.expectStdErrMatch("0 passed, 1 failed, 0 skipped (of 1 total)");
    rerun_still_fails.expectStdErrMatch("TESTS FAILED");

    const panic_fixture = b.addTest(.{
        .name = "panic-fixture",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/panic.zig"),
            .target = target,
        }),
        .test_runner = .{ .path = b.path("src/runner.zig"), .mode = .simple },
    });
    const panic_check = b.addRunArtifact(panic_fixture);
    panic_check.has_side_effects = true;
    panic_check.removeEnvironmentVariable("TESTINGX_EXPECT_SEED");
    panic_check.expectExitCode(1);
    panic_check.expectStdOutEqual("");
    panic_check.expectStdErrMatch("PANIC in test \"panic demonstration\": intentional panic");
    panic_check.expectStdErrMatch("tests/panic.zig");
    test_step.dependOn(&panic_check.step);

    const bench_panic_fixture = addBenchExe(b, .{
        .name = "bench-panic-fixture",
        .module = mod,
        .root_source_file = b.path("tests/bench_panic.zig"),
        .target = target,
    });
    const bench_panic_check = addBenchCheck(b, test_step, bench_panic_fixture, 1);
    bench_panic_check.addArgs(&.{ "--filter=^Panic$", "--no-env" });
    bench_panic_check.expectStdErrMatch("PANIC in benchmark \"Panic\": intentional panic");
    bench_panic_check.expectStdErrMatch("tests/bench_panic.zig");

    const bench_sub_panic_check = addBenchCheck(b, test_step, bench_panic_fixture, 1);
    bench_sub_panic_check.addArgs(&.{ "--filter=^Sub/Child$", "--no-env" });
    bench_sub_panic_check.expectStdErrMatch("PANIC in benchmark \"Sub/Child\": sub panic");
    bench_sub_panic_check.expectStdErrMatch("tests/bench_panic.zig");

    // Self-host: benchmark the library with itself, fast.
    const run_bench = addBench(b, .{
        .module = mod,
        .root_source_file = b.path("benchmarks/bench.zig"),
        .target = target,
    });
    run_bench.addPassthruArgs();

    const bench_step = b.step("bench", "Run benchmarks");
    bench_step.dependOn(&run_bench.step);

    // A stable path for one bench binary: what `--disasm` and `perf record`
    // point at. `zig build bench` runs from the cache, which moves.
    const bench_bin = b.addInstallArtifact(addBenchExe(b, .{
        .module = mod,
        .root_source_file = b.path("benchmarks/bench.zig"),
        .target = target,
    }), .{});
    const bench_bin_step = b.step(
        "bench-bin",
        "Install zig-out/bin/bench for disassembly and perf",
    );
    bench_bin_step.dependOn(&bench_bin.step);

    // `--disasm` in a benchmark executable that links libc. glibc reports the
    // main program through `dl_iterate_phdr` with an empty name, and std turns
    // that into MissingDebugInfo, so this is the case that used to print "no
    // symbol" for an intact binary (issue #5). The symbol table is ELF-only, so
    // the check runs where the object format is ELF.
    if (target.result.ofmt == .elf) {
        const libc_bench = addBenchExe(b, .{
            .module = mod,
            .root_source_file = b.path("benchmarks/libc.zig"),
            .target = target,
        });
        libc_bench.root_module.link_libc = true;

        const disasm = b.addRunArtifact(libc_bench);
        disasm.addArg("--disasm=Libc/getpid");
        disasm.expectExitCode(0);
        disasm.expectStdOutMatch("BenchmarkLibc/getpid\n  libc.benchmarkGetpid  ");
        test_step.dependOn(&disasm.step);
    }

    const check = b.step("check", "Compile tests and the benchmark executable without running");
    check.dependOn(&tests.step);
    // Compiling this fixture is the check that a fuzz-only module builds
    // without the bench engine: it imports testingx for `fuzzBytes` alone.
    check.dependOn(&fuzz_bytes_tests.step);
    check.dependOn(&fuzz_bytes_builtin.step);
    check.dependOn(&fuzz_probe.step);
    check.dependOn(&addBenchExe(b, .{
        .module = mod,
        .root_source_file = b.path("benchmarks/bench.zig"),
        .target = target,
    }).step);
}

fn addFixtureChecks(
    b: *std.Build,
    test_step: *std.Build.Step,
    fixtures: *std.Build.Step.Compile,
) void {
    // Expected failures must not hide new failures in the runner.
    const suite = addRunnerCheck(b, test_step, fixtures, 1);
    suite.addArg("--seed=0x1234");
    suite.setEnvironmentVariable("TESTINGX_EXPECT_SEED", "0x1234");
    suite.expectStdErrMatch("8 passed, 2 failed, 1 skipped, 1 leaked, 1 error logs (of 11 total)");
    suite.expectStdErrMatch("(seed: 0x1234)\nTESTS FAILED\n");
    // Quiet is the default without a terminal: passing tests print nothing,
    // so the first line after the run header is the first failure.
    suite.expectStdErrMatch("testingx: Running 11 tests...\n--- FAIL: intentional failure (");
    suite.expectStdErrMatch("--- FAIL: memory leak detection (");
    suite.expectStdErrMatch("--- FAIL: emits error log but succeeds (");

    const filtered = addRunnerCheck(b, test_step, fixtures, 0);
    filtered.addArg("--filter=fuzz");
    filtered.expectStdErrMatch("3 passed, 0 failed, 0 skipped (of 3 total)");

    const fail_fast = addRunnerCheck(b, test_step, fixtures, 1);
    fail_fast.addArg("--fail-fast");
    fail_fast.expectStdErrMatch("2 passed, 1 failed, 1 skipped (of 11 total)");

    // --list prints the names the filters match, to stdout, and runs nothing.
    const listed = addRunnerRun(b, test_step, fixtures, 0);
    listed.addArg("--list");
    listed.addArg("--filter=fuzz");
    listed.expectStdErrEqual("");
    listed.expectStdOutMatch("fixtures.test.fuzz: simple corpus\n");

    // --skip removes from the filter's selection, and a skip that empties the
    // run passes instead of reporting a filter mistake.
    const skipped = addRunnerCheck(b, test_step, fixtures, 0);
    skipped.addArg("--filter=fuzz");
    skipped.addArg("--skip=without");
    skipped.expectStdErrMatch("2 passed, 0 failed, 0 skipped (of 2 total)");

    const skipped_all = addRunnerCheck(b, test_step, fixtures, 0);
    skipped_all.addArg("--filter=fuzz");
    skipped_all.addArg("--skip=fuzz");
    skipped_all.expectStdErrMatch("0 passed, 0 failed, 0 skipped (of 0 total)");

    // Artifacts: a failed test keeps its directory and the failure names it,
    // a passing test's directory is deleted.
    const artifacts = addRunnerCheck(b, test_step, fixtures, 1);
    artifacts.addArg("--filter=intentional failure");
    artifacts.addArg("--artifacts=zig-out/test-artifacts");
    artifacts.expectStdErrMatch(
        "    artifacts: zig-out/test-artifacts/fixtures.test.intentional_failure\n",
    );

    const artifact_file = b.addSystemCommand(&.{
        "cat",
        "zig-out/test-artifacts/fixtures.test.intentional_failure/output.txt",
    });
    artifact_file.step.dependOn(&artifacts.step);
    artifact_file.expectStdOutEqual("hello from the failure\n");
    test_step.dependOn(&artifact_file.step);

    const passing_artifacts = addRunnerCheck(b, test_step, fixtures, 0);
    passing_artifacts.addArg("--filter=string equality");
    passing_artifacts.addArg("--artifacts=zig-out/test-artifacts");
    const artifact_gone = b.addSystemCommand(&.{
        "sh",
        "-c",
        "test ! -d zig-out/test-artifacts/fixtures.test.string_equality_passes",
    });
    artifact_gone.step.dependOn(&passing_artifacts.step);
    test_step.dependOn(&artifact_gone.step);

    const dots = addRunnerCheck(b, test_step, fixtures, 0);
    dots.addArg("--filter=basic arithmetic");
    dots.addArg("--format=dots");
    dots.expectStdErrMatch("\n.\n");

    const plain = addRunnerCheck(b, test_step, fixtures, 0);
    plain.addArg("--filter=basic arithmetic");
    plain.addArg("--format=verbose");
    plain.addArg("--plain");
    plain.expectStdErrMatch("--- PASS: basic arithmetic passes (");

    // Quiet without a TTY prints no line for a passing test at all.
    const quiet = addRunnerCheck(b, test_step, fixtures, 0);
    quiet.addArg("--filter=basic arithmetic");
    quiet.expectStdErrMatch(
        "testingx: Running 1 test...\ntestingx: 1 passed, 0 failed, 0 skipped (of 1 total)",
    );

    const testname = addRunnerCheck(b, test_step, fixtures, 1);
    testname.addArg("--format=testname");
    testname.addArg("--filter=basic arithmetic,skip demonstration,intentional failure");
    testname.expectStdErrMatch("✔ basic arithmetic passes (");
    testname.expectStdErrMatch("∅ skip demonstration (");
    testname.expectStdErrMatch("✖ intentional failure (");

    const verbose = addRunnerCheck(b, test_step, fixtures, 0);
    verbose.addArg("--format=verbose");
    verbose.addArg("--filter=basic arithmetic");
    verbose.expectStdErrMatch(
        "=== RUN basic arithmetic passes\n--- PASS: basic arithmetic passes (",
    );

    // Verbose prints the log of a passing test too; quiet and dots do not.
    const verbose_log = addRunnerCheck(b, test_step, fixtures, 0);
    verbose_log.addArg("--format=verbose");
    verbose_log.addArg("--filter=string equality");
    verbose_log.expectStdErrMatch("\n    [default] (info): comparing hello\n");

    const counted = addRunnerCheck(b, test_step, fixtures, 0);
    counted.addArg("--count=2");
    counted.addArg("--filter=basic arithmetic");
    counted.expectStdErrMatch("2 passed, 0 failed, 0 skipped (of 2 total)");

    // The same shuffle seed must always produce the same order.
    const shuffle_a = addRunnerCheck(b, test_step, fixtures, 0);
    shuffle_a.addArg("--format=testname");
    shuffle_a.addArg("--filter=fuzz");
    shuffle_a.addArg("--shuffle=8");
    shuffle_a.expectStdErrMatch(
        "testingx: Running 3 tests...\n✔ fuzz without a corpus runs an empty smoke test (",
    );

    const shuffle_b = addRunnerCheck(b, test_step, fixtures, 0);
    shuffle_b.addArg("--format=testname");
    shuffle_b.addArg("--filter=fuzz");
    shuffle_b.addArg("--shuffle=8");
    shuffle_b.expectStdErrMatch(
        "testingx: Running 3 tests...\n✔ fuzz without a corpus runs an empty smoke test (",
    );

    const shuffle_off = addRunnerCheck(b, test_step, fixtures, 0);
    shuffle_off.addArg("--format=testname");
    shuffle_off.addArg("--filter=fuzz");
    shuffle_off.addArg("--shuffle=off");
    shuffle_off.expectStdErrMatch("testingx: Running 3 tests...\n✔ fuzz: simple corpus (");

    // The slowest section is a summary section, printed after the status line.
    const slowest = addRunnerCheck(b, test_step, fixtures, 0);
    slowest.addArg("--filter=basic arithmetic,testing.io and environ are initialized");
    slowest.addArg("--slowest=2");
    slowest.expectStdErrMatch("testingx: slowest 2 tests:");
    slowest.expectStdErrMatch("ms  testing.io and environ are initialized\n");
    slowest.expectStdErrMatch("ms  basic arithmetic passes\n");

    // Anchored: the glob grammar, shared with the benchmark filter. Filters
    // match the fully-qualified name.
    const anchored = addRunnerCheck(b, test_step, fixtures, 0);
    anchored.addArg("--filter=^fixtures.test.skip demonstration$");
    anchored.expectStdErrMatch("0 passed, 0 failed, 1 skipped (of 1 total)");

    // A filter that matches nothing fails the run instead of passing silently.
    const empty = addRunnerCheck(b, test_step, fixtures, 1);
    empty.addArg("--filter=no matching test");
    empty.expectStdErrMatch("no tests matched filter");

    // --allow-empty-filter turns that into a passing zero summary, so a build
    // can forward one filter to every test binary.
    const empty_allowed = addRunnerCheck(b, test_step, fixtures, 0);
    empty_allowed.addArg("--filter=no matching test");
    empty_allowed.addArg("--allow-empty-filter");
    empty_allowed.expectStdErrMatch(
        "testingx: 0 passed, 0 failed, 0 skipped (of 0 total) in ",
    );
    empty_allowed.expectStdErrMatch("ALL TESTS PASSED\n");

    // A shared CI workflow can set the same policy through the environment.
    const env_empty_allowed = addRunnerCheck(b, test_step, fixtures, 0);
    env_empty_allowed.setEnvironmentVariable("TESTINGX_ALLOW_EMPTY_FILTER", "1");
    env_empty_allowed.addArg("--filter=no matching test");
    env_empty_allowed.expectStdErrMatch("ALL TESTS PASSED\n");

    // A shared CI workflow can set the format through the environment.
    const env_format = addRunnerCheck(b, test_step, fixtures, 0);
    env_format.setEnvironmentVariable("TESTINGX_FORMAT", "testname");
    env_format.addArg("--filter=basic arithmetic");
    env_format.expectStdErrMatch("✔ basic arithmetic passes");

    // A command-line flag wins over the environment.
    const env_overridden = addRunnerCheck(b, test_step, fixtures, 0);
    env_overridden.setEnvironmentVariable("TESTINGX_FILTER", "no matching test");
    env_overridden.addArg("--filter=basic arithmetic");
    env_overridden.expectStdErrMatch("1 passed, 0 failed, 0 skipped (of 1 total)");
}

/// `testingx.check` reports a seed and a shrunk input. Each check matches
/// consecutive lines, so output from a shrink attempt breaks it.
fn addCheckChecks(
    b: *std.Build,
    test_step: *std.Build.Step,
    fixtures: *std.Build.Step.Compile,
) void {
    for ([_]struct { []const u8, []const u8 }{
        .{
            "unsorted",
            \\testingx: Running 1 test...
            \\check: run 1 failed with error.TestExpectedEqual (seed: 0x1234)
            \\check: shrunk input:
            \\    "\x01\x00"
            \\expected true, found false
        },
        .{
            "stack",
            \\error.WrongItem (seed: 0x1234)
            \\check: shrunk input:
            \\    .{ .push = 0 }
            \\    .{ .push = 0 }
            \\    .{ .push = 1 }
            \\    .{ .pop = void }
            \\--- FAIL: stack (
        },
        .{
            "panics",
            \\testingx: Running 1 test...
            \\check: input:
            \\    254
            \\    "G\xdf"
            \\the body prints 254
            \\PANIC in test "panics": too large (seed: 0x127c)
        },
        .{
            "panics while shrinking",
            \\check: run 1 failed with error.TooLarge (seed: 0x1234)
            \\check: input:
            \\    0
            \\PANIC in test "panics while shrinking": zero (seed: 0x1234)
        },
        .{
            "keeps state",
            \\testingx: Running 1 test...
            \\check: run 3 failed with error.ThirdRun (seed: 0x1236)
            \\the body prints 3
            \\check: replaying the run did not fail; the test depends on something other than Gen
        },
    }) |case| {
        const name, const expected = case;
        const run = addRunnerCheck(b, test_step, fixtures, 1);
        run.addArgs(&.{ "--seed=0x1234", b.fmt("--filter=^check.test.{s}$", .{name}) });
        run.expectStdErrMatch(expected);
    }
    const segfault = b.addRunArtifact(fixtures);
    segfault.has_side_effects = true;
    segfault.addArgs(&.{ "--seed=0x1234", "--filter=^check.test.segfaults$" });
    segfault.addCheck(.{ .expect_term = .{ .signal = .ABRT } });
    segfault.expectStdErrMatch(
        \\testingx: Running 1 test...
        \\check: input:
        \\    930
        \\CRASH in test "segfaults" (seed: 0x1239)
        \\Segmentation fault at address 0x8
    );
    test_step.dependOn(&segfault.step);

    const skipped = addRunnerCheck(b, test_step, fixtures, 0);
    skipped.addArg("--filter=^check.test.skips$");
    skipped.expectStdErrMatch("0 passed, 0 failed, 1 skipped (of 1 total)");
}

fn addRunnerRun(
    b: *std.Build,
    parent: *std.Build.Step,
    tests: *std.Build.Step.Compile,
    exit_code: u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    run.has_side_effects = true;
    // Ambient runner settings must not change what these checks assert.
    for ([_][]const u8{
        "TESTINGX_EXPECT_SEED",
        "TESTINGX_FORMAT",
        "TESTINGX_FILTER",
        "TESTINGX_SKIP",
        "TESTINGX_TIMEOUT",
        "TESTINGX_FAIL_FAST",
        "TESTINGX_ALLOW_EMPTY_FILTER",
        "NO_COLOR",
    }) |key| run.removeEnvironmentVariable(key);
    run.expectExitCode(exit_code);
    parent.dependOn(&run.step);
    return run;
}

fn addRunnerCheck(
    b: *std.Build,
    parent: *std.Build.Step,
    tests: *std.Build.Step.Compile,
    exit_code: u8,
) *std.Build.Step.Run {
    const run = addRunnerRun(b, parent, tests, exit_code);
    run.expectStdOutEqual("");
    return run;
}

fn addBenchCheck(
    b: *std.Build,
    parent: *std.Build.Step,
    bench_exe: *std.Build.Step.Compile,
    exit_code: u8,
) *std.Build.Step.Run {
    const run = b.addRunArtifact(bench_exe);
    run.has_side_effects = true;
    for ([_][]const u8{
        "TESTINGX_BENCH_FILTER",
        "TESTINGX_BENCH_JSONL",
        "TESTINGX_BENCH_CYCLES",
    }) |key| run.removeEnvironmentVariable(key);
    run.expectExitCode(exit_code);
    parent.dependOn(&run.step);
    return run;
}
