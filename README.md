<p align="center">
  <h1 align="center">swift-git</h1>
  <p align="center">Fast local git in pure Swift, for coding agents and apps that show what changed.</p>
</p>

<p align="center">
  <a href="https://github.com/aleroot/swift-git/actions/workflows/ci.yml"><img src="https://github.com/aleroot/swift-git/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Swift-6.4-F05138?logo=swift&logoColor=white" alt="Swift 6.4">
  <img src="https://img.shields.io/badge/platform-macOS%2027.3%2B-blue" alt="Platforms">
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-green" alt="License"></a>
</p>

swift-git reads status, diffs, history, branches and revisions straight from disk.
[Agent workflows](docs/USAGE.md#agent-workflows) include regex file search, isolated worktrees,
private session snapshots, selective staging, unified-patch application, local commits and
amends, branch fast-forward and deletion, conflict resolution and stashes.
It uses the system’s libz and CryptoKit.
It runs no git processes and makes no network requests.

```swift
import SwiftGit

let repository = try Repository(at: projectURL)

let status = try repository.status()              // staged, edited, untracked, conflicted
let diff = try repository.diff(.workingTree())    // everything not committed yet
print(diff.unifiedText)                           // in `git diff` format, for a view or a model
```

## Highlights

- **Fast.** Faster than the `git` command on every operation measured, 1.2x to 11x on a
  repository just opened and more on one kept open. See [Performance](#performance).
- **Tested against git.** Status, diffs, renames, merge bases and histories are compared with the
  output of the installed `git`, on fixtures, on git's own repository and on Linux.
- **Complete where it matters.** Merge conflicts, rename detection, submodules, linked worktrees,
  `.gitignore`, `.gitattributes`, line endings, Git LFS pointers, SHA-256 repositories and revisions
  such as `HEAD~3` or `main@{upstream}`.
- **Built for apps.** `Repository` is `Sendable`, calls stop when their task is cancelled, caches
  are bounded and empty under memory pressure, and a damaged repository throws a `GitError`.

## Installation

```swift
dependencies: [
    .package(url: "https://github.com/aleroot/swift-git", from: "0.1.3"),
],
targets: [
    .target(name: "MyApp", dependencies: [
        .product(name: "SwiftGit", package: "swift-git"),
    ]),
]
```

Requires Swift 6.4 (Xcode 27.3) and macOS 27.3 or later.

The agent APIs described below are on the development branch. When using a release,
check that it contains the APIs you need.

## Usage

Open a repository once and keep it: every call reads its current state, and later calls are faster.

```swift
import SwiftGit

let repository = try Repository(at: projectURL)        // working tree, a directory inside it, or .git

// Where am I?
let head = try repository.head()                       // .branch(name:tip:) or .detached
let branches = try repository.branches(.local)        // use isCurrent to mark the selection
// After the user chooses a branch, call try repository.switchBranch(to: selectedBranch)
let state = repository.state()                         // .merge, .rebase, ... or .none

// What changed?
let status = try repository.status()                   // one entry per path: staged + unstaged + conflict
let changes = try repository.changes(.workingTree())   // the cheap list: HEAD → working tree
let patch = try repository.patch(for: changes[0])      // hunks of one file, on demand
let text = try repository.diff(.staged).unifiedText    // like `git diff --cached`

// What did this branch do, compared with main?
let main = try repository.resolve("main")
if let tip = head.commitID, let base = try repository.mergeBase(main, tip) {
    let counts = try repository.aheadBehind(local: tip, upstream: main)
    let branchChanges = try repository.changes(.workingTree(base: base))
}

// Attribute lines at HEAD and reuse the result after edits
if let blame = try repository.blame(path: "Sources/App/Main.swift") {
    for hunk in blame.hunks { print(hunk.lines, hunk.originalPath, hunk.originalLines) }
}

// History
let commits = try repository.log(limit: 50)
let fileHistory = try repository.log(path: "Sources/App/Main.swift")
let shown = try repository.diff(.commit(commits[0].id))                // like `git show`
let old = try repository.blob(at: "README.md", in: try repository.resolve("HEAD~3"))

// Search Swift sources for parser functions
var search = SearchOptions()
search.isRegex = true
search.paths = ["Sources"]
let hits = try repository.search("func\\s+parse", options: search)
```

Calls are synchronous and read the disk, so make them off the main actor. For a large comparison,
prefer `changes(_:)` and then `patch(for:)` per file to `diff(_:)`. A file too large to diff, or
unreadable, has no hunks: `FilePatch.omission` says why.

| `DiffTarget` | Compares | Like |
|---|---|---|
| `.unstaged` | index → working tree | `git diff` |
| `.staged` | `HEAD` → index | `git diff --cached` |
| `.workingTree(base:)` | a commit (default `HEAD`) → working tree | `git diff HEAD` |
| `.commit(id)` | first parent → commit | `git show` |
| `.between(old, new)` | any two commits or trees | `git diff old new` |

Cancellation, memory limits and sandboxed apps are covered in [docs/USAGE.md](docs/USAGE.md).

## Performance

git's own repository: 83,000 commits, 4,881 files, 140 of them changed. Milliseconds, median of 15
runs (fewer for the slowest), on an Apple M4 Pro against git 2.50.1. git's time is the whole
command, including about 4 ms of process start.

| Operation | `git` | First call | | Kept open | |
|---|---:|---:|---:|---:|---:|
| `status` | 25.4 | 10.0 | **2.5x** | 7.5 | **3.4x** |
| Diff of everything uncommitted | 52.9 | 14.1 | **3.8x** | 10.0 | **5.3x** |
| Show a commit with its diff | 8.0 | 1.6 | **4.9x** | 0.7 | **12x** |
| Log, 200 commits | 8.6 | 2.2 | **3.9x** | 0.2 | **36x** |
| Ahead/behind across 200 commits | 29.9 | 11.9 | **2.5x** | 0.7 | **43x** |
| Diff across 200 commits (499 files) | 161.6 | 26.1 | **6.2x** | 24.3 | **6.7x** |
| Whole history of one file | 224.6 | 183.2 | **1.2x** | 83.1 | **2.7x** |
| Log, every commit | 468.2 | 176.6 | **2.7x** | 98.0 | **4.8x** |

Linux, memory, and how to repeat the measurements: [docs/BENCHMARKS.md](docs/BENCHMARKS.md).

## Limitations

Reftable, split indexes and sparse indexes throw `GitError.unsupported`. Content filters other than
Git LFS, replace references, and grafts are not supported. The full list, and the few places
where results differ from git's, are in [docs/COMPATIBILITY.md](docs/COMPATIBILITY.md).

## Documentation

- [Usage in an app](docs/USAGE.md)
- [Compatibility](docs/COMPATIBILITY.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Benchmarks](docs/BENCHMARKS.md)
- [Testing](docs/TESTING.md)

## License

[Apache License 2.0](LICENSE).
