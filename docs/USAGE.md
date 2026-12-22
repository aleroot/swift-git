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

## Memory

`status` needs the same memory whatever the size of the files: 5 MiB on git's repository,
10 MiB on Linux with its 97,000 files. `patch(for:)` checks sizes first and loads neither side of
a change when one exceeds `DiffOptions.maximumFileSize` (8 MiB by default); `header(of:)` gives
the size of a blob without reading it. `diff(_:)` stops adding hunks after
`DiffOptions.maximumDiffSize` bytes of lines (32 MiB by default): the remaining files are still
listed, and `FilePatch.omission` says why a file has no hunks.

What grows with a request is its result: prefer `changes(_:)` plus `patch(for:)` per visible file to
`diff(_:)` of a huge comparison, and pass a `limit` to `log`.

Caches hold up to 16 MiB of objects, 8 MiB of delta bases per pack and the graph of up to 131,072
commits. They are emptied when the system reports memory pressure, and by `purgeCaches()`.

## In a sandbox

Open the repository from a URL the app may read (a folder the user picked, with its
security-scoped access started). The user's `~/.gitconfig` and global ignore file live outside
that folder: pass `environment: .isolated` to leave them out explicitly, or an `Environment` with
the home directory your app can read.
