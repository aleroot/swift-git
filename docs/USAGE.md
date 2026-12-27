# Using swift-git in an app

## Switch local branches

Use the full reference name (`branch.id`) as the row identifier. Mark `isCurrent` in the
picker. Pass the selected value back on a background task so SwiftGit can check that its
tip still matches what the user saw.

```swift
let branches = try repository.branches(.local)

// When the user selects a row from this list
let selected = branches[selectedIndex]
try repository.switchBranch(to: selected)
let refreshed = try repository.branches(.local)
let status = try repository.status()
```

For a known local name, `try repository.switchBranch(to: "feature/ui")` uses its current tip.
There is no force option. A staged change, local edit, missing file or untracked file in the
way stops the switch. Unrelated edits remain staged or unstaged as before. On
`GitError.staleChange`, refresh the list and status before asking the user how to proceed.

Use trusted repositories and serialize switches with editor saves and other writes.
The current HEAD must have a commit. Switching supports existing local branches and
regular files, including executables. It rejects active operations, branches checked out
elsewhere, sparse checkouts, changes to symlinks, submodules or `.gitattributes`, unsupported
checkout conversions and file/directory replacements. The working tree and Git directory
must share a volume with rename-swap support. SwiftGit does not run hooks, update the
reflog, create tracking branches or fetch remotes.

SwiftGit rolls back on errors and cancellation. The switch spans multiple file renames,
so a process crash can interrupt it. If rollback cannot safely replace a concurrent edit,
the error identifies the recovery directory. Preserve that directory and inspect the
working tree and index before retrying.

## Restore a reviewed change

Keep the exact change or block shown in the preview. After confirmation, call one overload
on a background task. Check for unsaved editor buffers in the app before discarding edits.

```swift
// From StatusEntry.unstaged
try repository.restore(unstagedChange, in: .workingTree)

// From StatusEntry.staged
try repository.restore(stagedChange, in: .index)

// From a staged preview, after the user selects a block
let block = stagedPatch.restoreBlocks[selectedIndex]
try repository.restore(block, in: .index)
```

| Destination | Source | Effect |
|---|---|---|
| `.workingTree` | Index | Discards unstaged edits or restores a missing tracked file. Staging stays intact. |
| `.index` | HEAD | Unstages edits. A staged addition becomes untracked. Working files stay intact. |

Each block covers one run of changed lines. Adjacent runs separated by context are independent.
A staged rename restores both index paths in one transaction. Select the whole rename.
After a restore, refresh the affected paths. On `GitError.staleChange`, refresh and ask for
confirmation again. Never retry a destructive action with a newer change automatically.

Use trusted repositories with regular files and existing parent directories.
Both operations require write access to the Git directory for `index.lock`.
A busy lock returns `GitError.io` with `EEXIST`. Leave the other writer’s lock in place.
The writer requires an index checksum and rejects unknown extensions. It also
rejects conflicts, untracked files, submodules, symlinks, sparse and split indexes, and
unsupported checkout conversions. It does not run filters or hooks. Serialize editor saves
with restores. Atomic rename protects readers from partial contents, but cannot exclude
an external writer between the final check and rename. Cancellation stops before publication.
A successful restore does not change commits or references.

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
