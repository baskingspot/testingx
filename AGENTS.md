# AGENTS.md

Working notes for AI coding agents in baskingspot/testingx.

## What this is

A test runner that replaces the built-in one, and benchmarks that sit beside your tests. Both halves are one dependency.

## Layout

- `src/runner.zig` is the test runner, referenced as a `.test_runner` path. It compiles as its own module and cannot import any other file in this repo, so anything it needs is copied into it. The filter grammar is copied from `src/filter.zig`, and the fixture checks in `build.zig` pin both copies.
- `src/bench.zig` is the benchmark engine: registration (`add`, `addMod`), execution (`finish`), and sub-benchmarks (`run`). A spawned `B` is filled in place and owns a by-value `Io.Threaded` and `CountingAllocator`. Never copy a spawned `B`.
- `src/benchfmt.zig` is the Go benchmark format codec. Text output is the contract. A result line must start with `Benchmark`, which is format grammar: the writer adds it and the reader strips it. JSONL uses the registered names without the prefix. FAIL and SKIP are comments in text mode.
- `src/check.zig` is `check` and `Gen`. A run is a list of integers, and shrinking edits that list, so every random decision must go through `Gen.choose` or `Gen.goOn`, with 0 as the simplest. `check` sets `testing.random_seed` for each run and hides stderr while it tries inputs; `runner.zig` relies on the first and undoes the second when it reports a crash or a timeout. For a crash it also calls `on_crash`, which `check` sets to print the input. The built-in runner has no `on_crash`, so `check` hides less there. It must call `testing.fuzz` in every build, because the build system finds fuzz tests that way.
- `src/fixtures.zig` reads embedded test data: `fixtures(@embedFile(...))` returns a comptime archive value with `get`, `b64`, `hex`, `files`, and `find`, and `b64`/`hex` decode a single embedded blob. `src/txtar.zig` is the comptime-only parser behind it. It follows mattrobenolt/txtar's marker rules and reads only; it never formats.
- `src/root.zig` is the public surface. It also holds a test block that forces every module's tests to be analyzed. Without it, `zig build test` compiles the modules and runs zero tests.
- `src/bench_main.zig`, with `addBench` and `addBenchExe` in `build.zig`, builds a suite into a fast executable.
- `benchmarks/` is the self-host suite. `tests/check.zig` holds failing `check` tests whose output `build.zig` pins. `tests/` also holds runner fixtures with intentional failures, a panic, a timeout, and a flaky test.
- `docs/` is a Zola site on the baskingspot theme. The guide is `docs/content/_index.md`. `docs/migrate-from-zig-benchmark.md` is an internal handoff document and is not published.

## Environment

Zig 0.17. The flake is the tool contract, from `baskingspot/nix`: direnv loads the dev shell from `.envrc`, which is the current stable Zig 0.17 and provides `ziglint`, the docs tools, and `benchstat`. Nothing comes from the system PATH. The shell is already in it, so run commands directly. For another directory's dev shell, use `direnv exec <dir> <command>`. The justfile is the command interface: `just test`, `just bench`, `just bench-e2e`, `just check`, `just doc`, `just lint`, `just ci`. CI runs `just ci` on the default shell. Run `just fmt` before you commit.

## Rules

- Lint with `ziglint`, which the 0.17 shell provides: its deprecation rule reads the std `zig env` names, so a deprecation in the minimum supported Zig fires.
- Commit messages are one line, `area: summary`, and every commit is signed. Do not rewrite pushed history.
- Gate commands on their exit codes, and claim only what you ran.
- Format with `ziglint fmt` and lint with `ziglint`. `just fmt` and `just lint` run both. `.ziglint.zon` covers `build.zig`, `src`, `benchmarks`, and `tests`; keep those paths.
- This repo's GitHub settings come from `baskingspot/.github`, with `just settings`. Do not change them by hand.

## Output contracts

Change these only together with the fixture checks in `build.zig`, which assert exact stderr and exit codes:

- The test summary line is `testingx: N passed, M failed, K skipped (of T total) in Xms (seed: 0x...)`, then `ALL TESTS PASSED` or `TESTS FAILED`.
- The default test format is dots on a terminal and quiet otherwise. Quiet prints nothing for a passing test.
- Benchmark rows are benchfmt: `BenchmarkName<TAB>iters<TAB>value unit`.
- A filter that matches nothing fails the run. Test filters match the fully-qualified name; benchmark filters match the printed name and the registered name.

## Traps

- Do not import `src/runner.zig` from another file, and do not import another file from it. The second fails with `file exists in modules 'root' and 'root'`.
- `@intFromEnum` and `@enumFromInt` are `@backingInt` and `@fromBackingInt` in Zig 0.17, and `ziglint fmt` rewrites the old names. Write the 0.17 spelling.
- Do not add `has_side_effects` to test runs. In `.mode = .simple` the step declares no outputs, and Zig already reruns it.
- Environment variables set a default and flags win: `TESTINGX_FORMAT`, `TESTINGX_FILTER`, `TESTINGX_TIMEOUT`, `TESTINGX_FAIL_FAST`, `TESTINGX_ALLOW_EMPTY_FILTER`, `NO_COLOR`, plus `TESTINGX_BENCH_FILTER` and `TESTINGX_BENCH_JSONL` for benchmarks. The fixture checks strip them from the ambient environment.
- The docs build is part of `just ci` and fails on an unlabeled code fence.
- `@embedFile` resolves a path against the file that contains the builtin, not the caller of an inline function. The fixture helpers take embedded bytes for that reason; do not add a path-taking wrapper that calls `@embedFile` from this repo.
- In Zig 0.17.1, `zig build ... --fuzz=N` exits 0 even after a target error or crash during fuzzing (#9). Use `just fuzz` (which wraps the run in `fuzz-run` and checks the output) instead of trusting the raw exit code.
- In Zig 0.17.1, every test in a `--fuzz` artifact root must call `std.testing.fuzz`. A test that returns `error.SkipZigTest` before `std.testing.fuzz` stalls the fuzzer indefinitely with no output (#11). Keep one fuzz test per fuzz artifact root and guard replay-only checks inside the callback behind `!builtin.fuzz`.

## Docs

- The guide is written for people adopting the library, not for contributors. Keep it that way.
- The site deploys from CI after Terraform in `baskingspot/site` registers the Worker. Do not deploy by hand.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: the public API, expected behavior, performance a benchmark row would
show, a supported backend, or the build requirements. Docs, CI, and internal
refactors do not need one unless they change how someone uses the package.

Write from the user's side: what changed, and what they must do about it. Name
the symbol, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, dispatch the repo's `release.yml` with the version. The workflow
moves the Unreleased section into a dated heading, sets `.version` in
`build.zig.zon`, commits, tags, and opens the GitHub release. Do not tag by hand.
