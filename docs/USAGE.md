# Using swift-git in an app

## Cancellation

`status`, `changes`, `patch`, `diff`, `log`, `mergeBase` and `aheadBehind` stop when the task
that called them is cancelled, and throw `GitError.cancelled`: never a partial result, and nothing
half-computed is kept in the caches, so the next call is as right and as fast as ever. A viewer that
refreshes on every file-system event cancels the refresh it no longer needs:

```swift
refresh?.cancel()
refresh = Task.detached { [repository] in
    let status = try repository.status()        // throws GitError.cancelled once superseded
    await MainActor.run { show(status) }
}
```

The work is checked between directories, trees, files, 256 KiB pieces of a file, and every 16
commits, including on the worker threads. Measured on git's repository (83,000 commits, 140 changed
paths), a cancelled `status` or `diff` returns within 1 ms and `log` of all commits within 11 ms.
A call made outside any task runs to the end. Quick lookups (`head`, `branches`, `resolve`) do
not check: they take microseconds to a few milliseconds. Reading a blob larger than 16 MiB stops
between pieces.

## Editor saves and visible patches

Keep the current list from `status()` or `changes(.workingTree())`. Load several expanded
rows with `diff(for:options:)` to share configuration, attribute lookups and one byte budget.
Use the UI's order so the most important patches get the budget first.

```swift
let changes = try repository.changes(.workingTree())
let visible = Array(changes.prefix(8))
let preview = try repository.diff(for: visible)
```

After a save to a known tracked path, recheck just its unstaged side with
`try repository.unstagedChanges(forTrackedPaths: [path])`. Remove that unstaged entry
when the result is empty. This reads the index each time and checks exact paths on disk,
so group related saves in one call. It does not expand directories or discover untracked
files. Run a full refresh when paths are created or renamed, staging or HEAD changes,
ignore rules or attributes change, or a watcher misses events. Refresh combined
HEAD-to-disk changes with `changes(.workingTree())` to include staged edits.

## Memory

For a change viewer, keep one repository open and refresh the list with `status()` on a
background task. Use `changes(.workingTree())` when you want one combined change per path.
Load a patch only for the selected change and release it when the selection changes. For
example, a small preview can start with these limits.

```swift
var preview = DiffOptions()
preview.maximumFileSize = 512 * 1024
preview.maximumFileLines = 10_000
let patch = try repository.patch(for: change, options: preview)
```

The byte limit (default 8 MiB per side) checks sizes before line comparison. The line limit
(unlimited by default) checks both versions after conversion, before allocating line tables.
It protects against generated files with many short lines. Either limit reports
`patch.omission == .fileTooLarge`. An untracked file can still be read to compute its ID.
Ordinary file hashing streams bytes. Keyword expansion and checking a staged blob for CRLF
can require whole files in memory.

For a combined `diff(_:options:)`, `maximumDiffSize` (default 32 MiB) limits the returned
line text. Files past the cutoff remain listed with `.diffTooLarge`. This budget does not
apply to `patch(for:options:)`. Allow additional memory for line numbers, strings, matching
tables and concurrent workers. Rendering `unifiedText` creates another string. Pass a
`limit` to `log` when showing recent commits.

Caches hold up to 16 MiB of objects, 8 MiB of delta bases per pack and the graph of up to 131,072
commits. They are emptied when the system reports memory pressure, and by `purgeCaches()`.

## In a sandbox

Open the repository from a URL the app may read (a folder the user picked, with its
security-scoped access started). The user's `~/.gitconfig` and global ignore file live outside
that folder: pass `environment: .isolated` to leave them out explicitly, or an `Environment` with
the home directory your app can read.
