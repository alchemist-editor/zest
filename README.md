# zest

A test runner for Zig. It drives the test binaries Zig already builds, over
the protocol `zig build test` uses, and adds what a large suite needs:

- **Shards.** Several copies of the test binary run at once, each with its
  own share of the tests, balanced by how long each test took last time.
- **A time for every test**, a list of the slowest, and a results file, as
  JSON, as the JUnit XML that CI systems show, or as
  [CTRF](https://ctrf.io) JSON for test reporters that read any language's.
- **Run or skip tests by name** from a list file. This is the hook for
  running only the tests a change can affect.
- **One bad test costs one result.** A test that crashes the process or runs
  past the timeout is recorded, and the rest of the tests still run.
- **Skip a binary nothing changed for.** zest reads, from Zig's own cache,
  every file a test binary was built from, and records them when its tests
  pass. While none of them changes, there is nothing to build or run.

zest needs no change to your tests, no custom test runner and no library:
it talks to the stock runner inside the binary.

> Young, and written for Zig 0.17.0 (the test protocol changes between Zig
> releases). It runs every night in a large Zig codebase's CI on Linux, macOS
> and Windows: suites of up to about 600 tests through `zest run`, and a
> 2,300-test suite stamped and skipped through `zest stamp` and `zest fresh`.

## Build

```sh
zig build -Doptimize=ReleaseSafe      # zig-out/bin/zest
zig build test                        # unit tests, then zest against test/fixture.zig and itself
```

## Run your tests

zest takes a test binary. There are three ways to get it one.

From `zig test`:

```sh
zig test src/root.zig --test-no-exec -femit-bin=zig-out/my-tests
zest run zig-out/my-tests
```

From `build.zig`, by installing the test artifact:

```zig
const tests = b.addTest(.{ .name = "my-tests", .root_module = mod });
b.installArtifact(tests);            // zig build && zest run zig-out/bin/my-tests
```

Or with zest as a dependency (`zig fetch --save` its URL), as a build step
of your own:

```zig
const zest = @import("zest");

const run = zest.addRun(b, tests, .{ .shards = .auto });
b.step("zest", "Run the tests through zest").dependOn(&run.step);
```

`zig build zest` then builds zest and the tests and runs them, and `zig
build zest -- --filter parser` passes the rest to zest. [The build
helper](#the-build-helper) has its options.

A run prints a line a test, then what failed, the slowest tests and the
counts:

```
zest: 340 of 2310 tests in zig-out/bin/my-tests (Zig 0.17.0), 4 shards
PASS    [1]       0.4 ms  parser.test.empty input
FAIL    [3]      12.9 ms  parser.test.nested blocks
expected 5, found 4
/src/parser.zig:210:5: 0x1250931 in test.nested blocks (parser.zig)
...

Failed:
  FAIL     parser.test.nested blocks

Slowest:
      812.3 ms  render.test.offscreen page
      ...

339 passed, 1 failed in 4.0 s (4 shards; in tests 3.9 s, 3.9 s, 3.9 s, 3.9 s)
```

## Options

```
zest run [options] TEST_BINARY [-- arguments for the test binary]
zest list [options] TEST_BINARY [-- arguments for the test binary]
zest inputs [options] TEST_BINARY
zest stamp [options] TEST_BINARY --out FILE
zest fresh [options] STAMP
```

Which tests (`run` and `list`):

| Option | |
| --- | --- |
| `--filter TEXT` | Only tests whose name contains TEXT. Repeat for more. |
| `--only FILE` | Only the tests FILE names, one name a line. |
| `--skip FILE` | Not the tests FILE names. |

`--only` and `--skip` repeat. In a list file, blank lines and lines starting
with `#` are ignored. A name that matches no test is warned about, because a
list written for another build of the binary would otherwise select or skip
nothing without a word. `zest list` prints the names a selection leaves, in
the form the list files take.

How they run:

| Option | |
| --- | --- |
| `--shards N\|auto` | Copies of the test binary to run at once. Default 1; `auto` is half the cores, 1 to 8. |
| `--timings FILE` | Balance shards by the times in FILE, and write this run's times back to it. The file need not exist yet. |
| `--timeout SECONDS` | Stop a test that runs longer, record it as timed out and carry on with the next. |
| `--seed N` | The seed `std.testing` gets. Default 0. |
| `--cwd DIR` | Run the test binary in DIR. |

What is shown:

| Option | |
| --- | --- |
| `--quiet` | No line for a test that passed or skipped. |
| `--show-output` | Show what passing tests wrote to stderr too. |
| `--slowest N` | List the N slowest tests at the end. Default 10. |
| `--report FILE` | Write every result to FILE as JSON. |
| `--junit FILE` | Write every result to FILE as JUnit XML. |
| `--ctrf FILE` | Write every result to FILE as CTRF JSON (spec 0.3.0). |
| `--stamp FILE` | When every test of the binary ran and passed, write its stamp to FILE. See [Skip what did not change](#skip-what-did-not-change). |

zest makes the directory a file it writes goes in. In the JUnit file the
binary is the suite and every test a case: `parser.test.empty input` is the
case `empty input` of class `parser`. A failed test carries what it wrote to
stderr; one that crashed, timed out or was never reached is an error.

The CTRF file splits names the same way: the test above is named
`empty input`, its suite is `["<binary>", "parser"]`, and its `testId` is
the whole name Zig gave it. A failed test has a `message` and its stderr as
the `trace`. CTRF has no status for a test that crashed, timed out or was
never reached, so those are `other`, with zest's own word for it in
`rawStatus`. With several shards, `threadId` names the test's shard.

zest exits 0 when every test passed or skipped, 1 when one failed, crashed,
timed out or could not run, and 2 when zest itself could not run.

## Skip what did not change

A test binary's result stands until something it was built from changes.
Zig's compiler already knows what that is: beside every output in the cache
it keeps the list of files it read on the way, each with a digest of its
contents. zest reads that list.

```sh
zest inputs zig-out/bin/my-tests
```

```
c/add.c
c/add.h
src/note.txt
src/root.zig
tools/gen.zig
tools/table.txt
```

That is every file of yours behind the binary: the sources the compiler
reached from the root file, what they `@embedFile`, the C sources and headers
of a library it links, and for a file a build step generated, the generator's
own source and what it was run on. Nothing is guessed from imports or
directory names, and a file the binary never reached is not listed.

To skip a binary, record those files when its tests pass, and ask before the
next build:

```sh
KEY="zig $(zig version), Debug"
if zest fresh my-tests.stamp.json --key "$KEY"; then
    echo "my-tests: nothing it was built from changed"
else
    zig build
    zest run zig-out/bin/my-tests --stamp my-tests.stamp.json --key "$KEY"
fi
```

`zest run --stamp` writes the stamp when the run had every test of the
binary and all of them passed or skipped. A run that `--filter`, `--only` or
`--skip` narrowed writes none and says so. A run with a failure writes none
and removes the stamp that was there: the binary's last result is what
`fresh` should go by, even when no file changed. `zest
stamp BINARY --out FILE` writes the same file on its own, for a binary whose
tests something else ran.

A stamp holds each file's path and a digest of its contents, plus
`build.zig` and `build.zig.zon`. `zest fresh` hashes the same paths again:
it exits 0 when every one matches, and 1, naming what differs, when a file
changed, is gone, or there is no stamp yet. Because it compares contents, a
fresh checkout, a touched file or a branch switched there and back are all
still fresh, and the stamp can be kept in a CI cache and read on another
machine.

| Option | |
| --- | --- |
| `--root DIR` | The directory paths are relative to. Default: the current directory. Use the same one for `stamp` and `fresh`; in CI, the repository's root. |
| `--key TEXT` | `stamp`, `fresh`: what else the result depends on. A stamp written under another key is stale. |
| `--also PATH` | `stamp`: record PATH too, a file or every file in a directory. For what the tests read when they run. Repeat for more. |
| `--out FILE` | `stamp`: the stamp to write. |
| `--build-root DIR` | `inputs`, `stamp`: where the build ran. Default: the directory a `.zig-cache` is in, else the current one. |
| `--cache-dir DIR` | `inputs`, `stamp`: the cache the binary was built in, for a copy outside it. Default: the nearest `.zig-cache` above the binary. |

`run --stamp FILE` takes every option `stamp` does but `--out`.

What a stamp holds, and what it leaves to you:

- **Your files, by content.** Anything under `--root` is recorded relative
  to it. A file outside it is recorded where it is on this machine, and
  `stamp` says so.
- **Files the tests read at run time are yours to name**, with `--also`. The
  compiler never saw them. A directory given to `--also` is recorded whole,
  so a file added to it makes the stamp stale too (`.git`, `.zig-cache`,
  `zig-out` and `zig-pkg` inside it are left out). A link to a file is
  recorded as that file's contents. A link to a directory is recorded as
  where it points, not followed: name the directory to `--also` as well.
- **A header is checked against this build when the cache can say which
  build that is.** A C source compiled more than one way (Debug and
  ReleaseFast, say) has an object in the cache for each. zest then records
  the headers of all of them, and `stamp` does not refuse over a digest that
  may be another build's.
- **The compiler, the target and the build's options go in `--key`.** The
  Zig lib's files and the `builtin.zig` Zig generates per target and mode
  are not hashed again; the stamp counts them under `unchecked`. Fetched
  packages are covered by the hashes in `build.zig.zon`. A build script
  split over several files, or one that reads the environment, needs those
  in `--also` or the key.
- **A stamp speaks for the whole binary.** `run --stamp` holds to that.
  `zest stamp` cannot know what ran: use it after the whole binary passed.

`stamp` refuses a binary whose files changed after it was built, since those
are not what the tests ran on. Both commands need the cache the binary was
built in: `zig build` always has one, and the binary can be the cached one or
an installed copy of it. A binary from `zig test -femit-bin=...` leaves no
record there. Zig keeps the record of each target's latest build only.

## The build helper

`zest.addRun(b, tests, options)` returns the `Run` step for `zest run` on a
test artifact. It starts in your build root, so the paths below are relative
to it, and it runs every time it is asked for.

```zig
const run = zest.addRun(b, tests, .{
    .shards = .auto,
    .timeout_seconds = 60,
    .skip = &.{b.path("test/slow.txt")},
    .timings = ".zest/timings.json",
    .junit = "zig-out/results.xml",
    .stamp = .{
        .path = ".zest/my-tests.stamp.json",
        .key = b.fmt("zig {s}, {t}", .{ builtin.zig_version_string, optimize }),
        .also = &.{"test/data"},
    },
});
```

| Field | |
| --- | --- |
| `filters`, `only`, `skip` | Which tests: texts a name must contain, and name lists as `LazyPath`s. |
| `shards`, `timeout_seconds`, `seed` | How they run. `shards` is `.auto` or `.{ .count = N }`. |
| `cwd` | Where the test binary runs, as a `LazyPath`: `b.path("../..")` for tests that read files from a repository's root above the build root. zest stays in the build root, so the other paths do not move. |
| `quiet`, `show_output`, `slowest` | What is shown. |
| `timings`, `report`, `junit`, `ctrf` | Files to write. |
| `stamp` | `.path`, `.key`, `.also`, and `.root` for a build root that is not the repository's. |
| `binary_args` | Arguments for the test binary itself. |
| `passthru` | Whether `zig build STEP -- ARGS` reaches zest. Default true. |
| `dependency`, `optimize` | The name zest has in your `build.zig.zon` (default `zest`), and how zest is built (default ReleaseSafe). |

`zest.artifact(b, .{})` is the zest executable itself, for a step the helper
does not cover: `b.installArtifact` it to have `zest fresh` beside your own
programs. `test/consumer` is a small project that does all of this, and CI
builds it on every system.

## In GitHub Actions

The repository is also an action: it builds zest with the Zig the job has
and puts it on `PATH`. The build lands in the job's Zig cache, so a job that
keeps one pays for it once.

```yaml
- uses: mlugg/setup-zig@v2
  with:
    version: 0.17.0
- uses: alchemist-editor/zest@COMMIT   # pin a commit
- run: |
    zig build install                  # a build that installs its test binary
    zest run zig-out/bin/my-tests --junit results.xml \
      --stamp "$ZIG_LOCAL_CACHE_DIR/my-tests.stamp.json" --key "zig 0.17.0, Debug, $RUNNER_OS"
```

`optimize` (default `ReleaseSafe`) is how zest is built. The `bin` output is
the directory the executable is in. For a test binary installed outside the
cache it was built in, and a cache that is not `.zig-cache` in the build
root, give `--cache-dir` and `--build-root`.

## How it behaves

**Shards.** Tests in a shard share a process, as they do under `zig build
test`; tests in different shards do not. Tests that pass alone but depend on
a test that ran before them in the same process will break when shards split
them, so start with the default of one. With a timings file, the longest
test is placed first, each on the shard with the least time so far, and a
test with no time counts as the median. Without one, tests are dealt round
robin. On a generated suite of 2,000 tests with a few slow ones, on four
cores: 15.8 s in one shard, 5.7 s in four dealt round robin, 4.0 s in four
balanced by timings.

**Failures.** A test fails when it returns an error, and also when it passes
but leaked memory from `std.testing.allocator` or called `std.log.err`, as
under `zig build test`. What a failed test wrote to stderr is shown under its
line.

**Crashes and timeouts.** When the binary exits in the middle of a test, that
test is recorded as crashed, with its stderr and how the process ended, and a
new process carries on with the next test. The same goes for a test stopped
at `--timeout`. A binary that will not start or list its tests ends the run
with status 2.

**Timings.** The timings file holds the last time of every test, in the
binary's order:

```json
{"tests":[
{"name":"parser.test.empty input","milliseconds":0.412},
{"name":"parser.test.nested blocks","milliseconds":12.9}
]}
```

A run that covers some of the tests keeps the old times of the rest. A test
that crashed or timed out keeps its old time. A results file from `--report`
has the same `tests` shape and works as `--timings` input.

## What is next

- Selection by test, inside a binary that does have to run: `zest` works out
  the `--only` list from a map of which source files each test executes.
  This is experimental: on a suite made mostly of tests that drive a whole
  application, most changes still select most of the suite.
- A real suite on it in CI: a stamp for each test binary kept in the CI
  cache, timings kept between runs, JUnit results on the pull request.

## Layout

| File | |
| --- | --- |
| `src/main.zig` | The commands: reads the files, starts the shards, prints. |
| `src/cli.zig` | The command line. |
| `src/plan.zig` | Which tests run, and how they are split over shards. |
| `src/run.zig` | The test protocol: one shard, one process at a time. |
| `src/timings.zig` | The timings file. |
| `src/manifest.zig` | Zig's cache manifests: the files an output was built from. |
| `src/stamp.zig` | The stamp file, and what differs from it. |
| `src/select.zig` | `inputs`, `stamp` and `fresh`: reads the cache and hashes the files. |
| `src/report.zig` | The lines, the summary and the results file. |
| `src/junit.zig` | The results as JUnit XML. |
| `src/ctrf.zig` | The results as CTRF JSON. |
| `build.zig` | The build, and `addRun` for a project that depends on zest. |
| `test/fixture.zig` | Tests that fail, leak, crash and hang on purpose; `zig build test` checks what zest makes of them, and that zest finds what the binary was built from. |
| `action.yml` | The GitHub Actions step: build zest, add it to `PATH`. |
| `test/consumer/` | A project that depends on zest and runs its tests with `addRun`. |

## Licence

MIT. See [LICENSE](LICENSE).
