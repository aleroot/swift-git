# Benchmarks

Every operation a change viewer runs, measured against the `git` command that answers the same
question. The suite is `Tests/Benchmarks`; it only reads the repository it is pointed at.

## Method

- **Machine.** Apple M4 Pro (10 performance and 4 efficiency cores), macOS 26.6, APFS.
  git 2.50.1 (Apple Git-155), Swift 6.3.
- **git's time** is the wall-clock time of the whole command, from `posix_spawn` to exit, with its
  output sent to `/dev/null`: what an application that shells out to git pays. The binary is
  started directly, not through the `/usr/bin/git` launcher. Process start is 4 ms of every
  figure (the `git version` row). git runs with `GIT_OPTIONAL_LOCKS=0`, so `git status` does not
  rewrite the index of the measured repository between runs.
- **swift-git's time** is measured in two situations. *First call*: a `Repository` is opened for
  the call, so nothing is cached and the library does all the work git does; opening is included.
  *Kept open*: the same call on a `Repository` that has made it before, which is what an
  application sees each time it refreshes. Both are in-process calls, built in release mode.
- **Each figure** is the median of 15 runs after 2 warm-up runs (5 or 7 runs for the slowest
  operations). The operating system's file cache is warm for both.
- **Results are compared before they are timed**: the test suite checks the same operations on the
  same repositories against git's output (`SWIFTGIT_REAL_REPOS`, see below).
- **Caveat.** Ratios depend on the machine, above all on what it costs to open a file, which both
  git and swift-git do for every directory they list and every file they hash. Here that is about
  40 µs, more than on many machines.

## Repositories

| | Commits | Files | State |
|---|---:|---:|---|
| git | 83,337 | 4,881 | fresh clone of `git/git`, then `BenchmarkFixture` with 120 edits: 140 paths changed (96 edited, 12 renamed, 12 deleted, some staged, 20 untracked) |
| git, with commit-graph | 83,337 | 4,881 | fresh clone, then `git commit-graph write --reachable`; working tree clean |
| Linux | 2 (shallow) | 97,617 | `git clone --depth 1` of `torvalds/linux` without the names that differ only in case, then `BenchmarkFixture` with 300 edits: 338 paths changed |

## Working tree

Milliseconds; the factor is git's time divided by swift-git's.

**git** (140 changed paths)

| Operation | `git` command | `git` | First call | | Kept open | |
|---|---|---:|---:|---:|---:|---:|
| Current branch | `symbolic-ref --short HEAD` | 4.81 | 0.74 | 6.5x | 0.12 | 40.1x |
| Status | `status --porcelain -z -uall` | 25.36 | 9.98 | 2.5x | 7.49 | 3.4x |
| Status, tracked files only | `status --porcelain -z -uno` | 11.84 | 7.28 | 1.6x | 5.15 | 2.3x |
| Diff of unstaged changes | `diff -M` | 38.58 | 11.06 | 3.5x | 8.25 | 4.7x |
| Diff of everything uncommitted | `diff -M HEAD` | 52.90 | 14.07 | 3.8x | 10.03 | 5.3x |
| Diff of staged changes | `diff -M --cached` | 14.35 | 3.32 | 4.3x | 1.75 | 8.2x |

**Linux** (338 changed paths)

| Operation | `git` | First call | | Kept open | |
|---|---:|---:|---:|---:|---:|
| Current branch | 5.20 | 0.56 | 9.3x | 0.08 | 66.8x |
| Status | 530.45 | 114.59 | 4.6x | 111.83 | 4.7x |
| Status, tracked files only | 122.24 | 71.81 | 1.7x | 66.44 | 1.8x |
| Diff of unstaged changes | 209.84 | 76.78 | 2.7x | 70.37 | 3.0x |
| Diff of everything uncommitted | 238.96 | 77.26 | 3.1x | 69.84 | 3.4x |
| Diff of staged changes | 24.02 | 9.13 | 2.6x | 4.99 | 4.8x |

`status` lists every untracked file, which is what `-uall` makes git do. git's default, `-unormal`,
names an untracked directory without looking inside it; in these repositories that changes little,
because few files are untracked.

On a first call, `status` hashes every file whose `lstat` data does not match the index, as git
does on every call. Kept open, it hashes a file again only when that data has moved.

## History

**git**

| Operation | `git` command | `git` | First call | | Kept open | |
|---|---|---:|---:|---:|---:|---:|
| Show a commit with its diff | `show -M HEAD` | 7.95 | 1.61 | 4.9x | 0.65 | 12.2x |
| Log, 200 commits | `log -n 200 --format='%H %an %s'` | 8.63 | 2.21 | 3.9x | 0.24 | 36.0x |
| Changed files across 200 commits | `diff --name-status -M HEAD~200 HEAD` | 9.92 | 2.47 | 4.0x | 0.90 | 11.0x |
| Diff across 200 commits, 499 files | `diff -M HEAD~200 HEAD` | 161.63 | 26.08 | 6.2x | 24.30 | 6.7x |
| Ahead/behind across 200 commits | `rev-list --left-right --count HEAD~200...HEAD` | 29.86 | 11.87 | 2.5x | 0.70 | 42.7x |
| Merge base | `merge-base HEAD~200 HEAD` | 29.54 | 11.90 | 2.5x | 0.67 | 44.1x |
| A file as of an old commit | `show HEAD~200:<file>` | 7.98 | 0.73 | 10.9x | 0.00 |  |
| Log of one file, 20 commits | `log -n 20 --format=%H -- <file>` | 224.06 | 179.43 | 1.2x | 81.36 | 2.8x |
| Branches | `branch -a --format=...` | 6.26 | 3.07 | 2.0x | 0.53 | 11.8x |
| Ahead/behind across 5,000 commits | `rev-list --left-right --count HEAD~5000...HEAD` | 233.92 | 73.29 | 3.2x | 12.26 | 19.1x |
| Changed files with renames across 5,000 commits | `diff --name-status -M HEAD~5000 HEAD` | 271.93 | 53.20 | 5.1x | 51.46 | 5.3x |
| Diff across 5,000 commits, 4,074 files | `diff -M HEAD~5000 HEAD` | 965.74 | 204.38 | 4.7x | 202.74 | 4.8x |
| Whole history of one file | `log --format=%H -- <file>` | 224.62 | 183.21 | 1.2x | 83.07 | 2.7x |
| Log, every commit | `log --format='%H %an %s'` | 468.24 | 176.56 | 2.7x | 98.05 | 4.8x |

The file whose log is listed has fewer than 20 commits, so both rows about it walk all of history.

**git, with a commit-graph**

| Operation | `git` | First call | | Kept open | |
|---|---:|---:|---:|---:|---:|
| Log, 200 commits | 8.06 | 1.42 | 5.7x | 0.28 | 28.8x |
| Ahead/behind across 200 commits | 8.11 | 2.17 | 3.7x | 1.34 | 6.1x |
| Merge base | 7.68 | 2.07 | 3.7x | 1.26 | 6.1x |
| Log of one file, 20 commits | 125.76 | 88.18 | 1.4x | 83.61 | 1.5x |
| Ahead/behind across 5,000 commits | 20.59 | 16.99 | 1.2x | 16.16 | 1.3x |
| Whole history of one file | 121.64 | 90.86 | 1.3x | 84.67 | 1.4x |
| Log, every commit | 457.10 | 114.92 | 4.0x | 107.57 | 4.2x |

The other rows do not walk history and are within a few percent of the table above.

### What bounds the slow rows

A walk through history reads one commit to learn which commit comes next, so it cannot be spread
over cores as it stands. Without a commit-graph each of those reads is a zlib stream to inflate,
with the same system libz git uses: 83,000 commits take about 200 ms on one core. Once a walk is
past 512 commits, swift-git reads ahead: packs store commits next to each other, and the reverse
index (`.rev`, written by git since 2.41) says where each starts, so blocks of them are decoded on
several cores before they are asked for. The deep ahead/behind count takes a third of the time
that way, for about the same CPU time; the one across 200 commits, which visits a few thousand,
takes twice the CPU time for 60% of the wait. A pack without a reverse index is walked one
commit at a time. The tree, parents and date of the commits read are kept (up to 131,072 of them,
about 200 bytes each), so the same question costs 12 ms the second time. A commit-graph removes
the inflation for both.

`log` first decides which commits to list and then decodes their authors and messages on several
cores. Its 2.7x (4.0x with a commit-graph) costs up to twice the CPU time.

The history of a path additionally reads the root tree of every commit it passes. Trees of
neighbouring commits are stored as deltas of each other, and each is rebuilt from the previous
one. Directories below the root are only read when their ID changes. This stays on one core:
splitting the trees among threads would save a quarter of the time for twice the CPU time, because
every thread has to rebuild the start of its own delta chain.

## Memory

Peak physical footprint of a process that makes one call, in MiB:

| Call | git | Linux |
|---|---:|---:|
| `status` | 5.0 | 9.6 |
| Diff of unstaged changes | 11.3 | |
| Ahead/behind across 5,000 commits | 60.8 | |
| Changed files with renames across 5,000 commits | 38.7 | |
| Diff across 200 commits (3.9 MB of patch text) | 88.4 | |
| Whole history of one file | 152.7 | |
| Diff across 5,000 commits (50 MB of patch text, 1.5 million lines) | 354.2 | |

The first rows are what a viewer does all the time. The last ones are dominated by their result,
or by the turnover of the 83,000 root trees a path history rebuilds; what stays allocated after
them is the caches, at most 16 MiB of objects, 8 MiB of delta bases per pack and the commits
walked. `Repository.purgeCaches()` and memory pressure empty all three.

## Size

A release build of an executable that calls status, diff, log and ahead/behind, linked with
`-dead_strip` and stripped, is 650 KB larger than one that does not use the library; 536 KB when
the package is built with `-Osize`.

## Change viewer on an 8 GB M1 Mac mini

Separate measurements with Swift 6.4.4 on macOS 27.3, using a local Swift project with
1,266 tracked files. A disposable clone had one comment appended to each of 40 Swift files.
With the index refreshed and the filesystem cache warm, the release working-tree benchmark
reported these medians in milliseconds.

| Operation | git | First call | Kept open |
|---|---:|---:|---:|
| Status including untracked files | 10.91 | 3.39 | 2.38 |
| Tracked status | 7.55 | 2.38 | 1.46 |
| Tracked diff against HEAD, including unified text | 15.18 | 3.77 | 2.46 |

For memory, a separate arm64 command-line client opened one repository, called `status()`
11 times, then `diff(.workingTree()).additions` 11 times without retaining previous results.
The figures below are median **whole-process** peak physical footprints from
`task_vm_info.ledger_phys_footprint_peak` across seven launches with `-O`. The process
started around 1.6 MiB. Calling `purgeCaches()` released cache references but did not
immediately reduce physical footprint in these runs.

| Working tree | After status | After diff |
|---|---:|---:|
| Clean | 3.16 MiB | 3.27 MiB |
| 40 edits | 4.13 MiB | 5.92 MiB |
| One untracked file with 250,000 repetitions of `x\n` | 2.22 MiB | 21.16 MiB |
| Same file with `maximumDiffSize = 4096` | 2.20 MiB | 2.75 MiB |

Before skipping line matching for pure insertions and deletions and checking the byte budget
early, both generated-file runs peaked at 54 MiB. Median diff time fell from 9.42 to 5.71 ms
for the full result and from 9.16 to 0.20 ms for the omitted result. Two-sided changes can
still require matching before the output size is known. See [preview limits](USAGE.md#memory).

With whole-module optimization, dead stripping and `strip`, the status and diff client
added 662,256 bytes at `-O` and 532,352 bytes at `-Osize` compared with the same Foundation
client without Git calls. App linking, UI retention and concurrent model inference were
outside these measurements.

### Swift 6.4 line index on macOS 27.3

The same standalone client compared commit `6697e5f` with the smaller-side line index
on this M1. Each row rewrites a tracked file of 100,000 lines. Line `i` changes from
`a<i>\n` to `b<i>\n`, using either the decimal index or the index modulo ten. All
deletions and additions are returned. These are medians over five launches per build,
alternating order, with 11 calls per launch.

| Input | Previous peak | New peak | Previous diff | New diff |
|---|---:|---:|---:|---:|
| Distinct lines | 30.63 MiB | 18.69 MiB | 10.46 ms | 9.05 ms |
| Ten repeating lines | 29.20 MiB | 17.27 MiB | 7.17 ms | 5.88 ms |

The 40-edit clone remained close to the earlier results. The release working-tree
benchmark measured 2.40 ms for repeated status and 2.45 ms for a tracked diff against
HEAD with unified text. The standalone client peaked at 6.00 MiB after diff, up from
5.91 MiB. Stripped executable size was unchanged at `-O` and 16 bytes smaller at `-Osize`.

### Editor saves and expanded files

On the same M1 and 40-edit clone, a separate release client measured 33 calls per
launch with the repository kept open. These are medians of seven launch medians,
alternating builds. The starting point was `d4be5e7`. The clone's index was refreshed
after checkout so that unchanged files predated the index timestamp.

| UI operation | Previous flow | New flow |
|---|---:|---:|
| Recheck one tracked file and load its patch after each atomic save | 1.437 ms | 0.301 ms |
| Load eight patches from the current list | 1.020 ms | 0.381 ms |
| Load 40 patches from the current list | 4.799 ms | 0.713 ms |
| Full status including untracked files | 2.438 ms | 2.369 ms |

The save measurement excludes writing the file. It compares a tracked-only unstaged
scan followed by selection with `unstagedChanges(forTrackedPaths:)`. Both then request
the patch. For expanded files, the previous loop called `patch(for:)` per row. The new
one calls `diff(for:)` once and reads structured patches. Separate calls now rehash
loaded working-tree bytes to account for intervening saves. Eight separate calls took
1.111 ms in the new build.

In a stripped `-Osize` client, switching to these two APIs added 640 bytes. Over five
launches, median whole-process peak footprint through status and 33 iterations of a
single-file recheck, one patch and eight visible patches fell from 5.08 to 4.66 MiB.
This memory test kept file contents fixed and excluded UI rendering.

For a read-only comparison on a repository with modified tracked files, use
`RUN_BENCHMARKS=1 SWIFTGIT_BENCH_REPO=/path/to/repository swift test -c release --filter RepositoryBenchmarks.changeViewer`.
It measures the recheck and patch operations separately without saving files.

## Restore on an 8 GB M1 Mac mini

Run `RUN_BENCHMARKS=1 swift test -c release --filter RestoreBenchmarks`.
The test creates a disposable repository with 10,000 tracked files. The selected file has
a 128 KiB base, two staged edits and two more edits on disk. Each result is the median
of 15 calls after two warmups. Setup, preview generation and verification are outside
the timed section. SwiftGit reuses one repository. Git times include process startup.

| Operation | SwiftGit | Git 2.54.0 |
|---|---:|---:|
| Restore the working file | 1.08 ms | 9.39 ms |
| Restore one working block | 1.08 ms | — |
| Unstage the file | 1.34 ms | 9.47 ms |
| Unstage one block, existing blob | 1.56 ms | — |
| Unstage one block, new blob | 1.83 ms | — |
| Unstage the file with all index timestamps ambiguous | 1.37 ms | — |

The last case sets the index timestamp earlier than all tracked files. Clearing the
cached sizes one entry at a time took 43.46 ms before batching.

A stripped release client that calls status, patch and restore was 70,112 bytes larger
than the status and patch client linked against 0.1.1. Both used Swift 6.4.4, `-O`,
`-dead_strip` and `strip -x` on macOS 27.3. This measures a standalone client.

## Local branch switching

On the Apple M1 with macOS 27.3 and Swift 6.4.4, a release build listed 1,000 packed
local branches in 2.04 ms (median of 15 warm calls). The fixture has 10,000 tracked
1 KiB files. Switch timings are medians of 16 alternating switches after two warmups.
The same repository instance is reused. Each Git command includes process startup.

| Changed files | Selected `Branch` | Short name | `git switch -q` |
|---:|---:|---:|---:|
| 1 | 3.43 ms | 3.49 ms | 63.52 ms |
| 100 | 58.33 ms | — | 81.15 ms |

The benchmark verifies HEAD after each switch and a clean status after each series.
It measures regular file replacements with repeated content. Different blobs, cold
caches and other filesystems may cost more. Git also maintains the reflog.
Run `RUN_BENCHMARKS=1 swift test -c release --filter SwitchBenchmarks` to reproduce
in a fresh temporary repository.

## Search and patch application

Apple M1, macOS 27.3, Swift 6.4.4, optimized build. Each time is the median of
seven calls after two warmups using an open repository. The search fixture
contains 10,000 tracked 4 KiB files. The first query stops after one match.
The second scans every file for an absent literal. The patch fixture alternates
forward and reverse edits on the last line of a file just under 8 MiB.

| Operation | Median ms | RSS before MiB | RSS after MiB | Peak RSS MiB |
|---|---:|---:|---:|---:|
| First matching line | 0.27 | 45.42 | 45.86 | 46.55 |
| No matches, full scan | 332.96 | 45.98 | 29.06 | 47.06 |
| Replace the final line | 7.60 | 49.05 | 50.66 | 50.66 |

RSS covers the whole test process, including Swift Testing, the allocator and fixture
setup. Before and after are snapshots around the warmups and timed calls. The peak
is the process high-water mark, shared by both search queries. Memory pressure can
lower the final RSS even when the process retains allocations.

Run the two fixtures separately to reproduce the measurements.

```bash
RUN_BENCHMARKS=1 swift test -c release --filter AgentBenchmarks.search
RUN_BENCHMARKS=1 swift test -c release --filter AgentBenchmarks.apply
```

## Reproducing

```bash
# Edits, renames, deletes and adds files in each clean clone (Tests/Benchmarks/BenchmarkFixture.swift).
git clone https://github.com/git/git /tmp/bench/git
SWIFTGIT_BENCH_PREPARE=/tmp/bench/git SWIFTGIT_BENCH_EDITS=120 swift test --filter BenchmarkFixture

git clone --depth 1 https://github.com/torvalds/linux /tmp/bench/linux
# Linux has names that differ only in case. Where the disk ignores case, drop those first.
(cd /tmp/bench/linux && git diff --name-only -z | xargs -0 git -c core.ignoreCase=false rm -q --cached -- &&
    git commit -qm "Drop colliding names")
SWIFTGIT_BENCH_PREPARE=/tmp/bench/linux SWIFTGIT_BENCH_EDITS=300 swift test --filter BenchmarkFixture

RUN_BENCHMARKS=1 SWIFTGIT_BENCH_REPO=/tmp/bench/git swift test -c release --filter Benchmarks
RUN_BENCHMARKS=1 SWIFTGIT_BENCH_REPO=/tmp/bench/linux swift test -c release --filter Benchmarks

# The same operations, checked against git's output instead of timed:
SWIFTGIT_REAL_REPOS=/tmp/bench/git:/tmp/bench/linux swift test -c release --filter RealRepository
```

`SWIFTGIT_BENCH_GIT` names the git binary to compare with when it is not the one Xcode or the
command line tools install.
