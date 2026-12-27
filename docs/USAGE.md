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
must share a volume with rename-swap support. SwiftGit writes branch creation and checkout
reflogs when the configuration supplies a user name and email and enables logging
by default or explicitly. It does not run hooks, create tracking branches or fetch remotes.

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

## Agent workflows

Run synchronous calls away from the main actor. Use trusted repositories and serialize
mutations with saves, Git commands and other writers. Keep an editor's unsaved buffers
separate. Git locks coordinate cooperating writers. Several file renames can be visible
during one operation. Cancellation or an error before publication triggers rollback of
prepared changes. A crash or a concurrent write can require manual recovery.

### Discover files and limit review output

```swift
let tracked = try repository.files(.tracked)
let untracked = try repository.files(.untracked)
let excluded = try repository.isIgnored("build/output.o")
let matches = try repository.search("TODO", in: .workingTree, limit: 20)

var options = DiffOptions()
options.paths = ["Sources", "Tests"]
options.excluding = ["Sources/Generated"]
options.maximumFileSize = 512 * 1024
options.maximumDiffSize = 128 * 1024
let stats = try repository.diffStats(.workingTree(), options: options)
let preview = try repository.diff(.workingTree(), options: options).preview(maximumBytes: 16_384)
```

`enumerateFiles(.tracked)` visits index paths without building a path array. Return false
from the closure to stop. Tracked paths include missing files. Working tree discovery
adds visible untracked paths and skips missing tracked files. Search reads working bytes
and returns one match per line. Binary files, symlinks and files over the size limit are
skipped. A match can include a long line. Ignore rules apply to untracked files and are
not a privacy boundary. Review sensitive paths before sharing any content with a model.

Use `SearchOptions` for literal or ICU regular expression searches. Options control
case sensitivity, path filters, context lines and the per-file size limit.
The results are always in path order.

```swift
var search = SearchOptions()
search.isRegex = true
search.ignoresCase = true
search.paths = ["Sources"]
search.excluding = ["Sources/Generated"]
search.contextLines = 2
search.limit = 50
let hits = try repository.search("func\\s+parse", options: search)
for file in hits.files {
    for match in file.matches { print(file.path, match.line, match.text) }
}
// Stop at the first matching line in each file.
search.mode = .filesWithMatches
let names = try repository.search("TODO", options: search).files.map(\.path)
```

In content mode `limit` caps the number of matches. In the other modes it caps
the number of files. `.filesWithMatches` stops at the first matching line in each
file and reports 1. Use `.count` for the total number of matching lines per file.
When `limitReached` is true, more results may exist. Both `SearchMatch.before`
and `.after` follow file order. An invalid pattern throws `GitError.unsupported`.

The engine reads up to four files concurrently. Content searches with context
process one file at a time to bound temporary memory. Returned lines and their
context remain in memory, so choose the match limit and context size together.

Diff path filters select literal repository-relative files or directories after rename detection.
Either name can match and exclusions win. Filters limit output and patch construction.
A full status scan can still be necessary. Check `stats.binaryPaths`, `stats.omittedPaths`
and `preview.omittedPaths`. The preview limits UTF-8 bytes including headers and keeps
complete patches. The diff limits control how much work is done before rendering.

### Apply a reviewed patch

```swift
// The working file currently contains the original line.
let patch = "--- f.txt\n+++ f.txt\n@@ -1 +1 @@\n-original\n+edited\n"
var check = ApplyOptions()
check.check = true
try repository.apply(patch, options: check)
try repository.apply(patch)
// To undo a patch that was just applied:
var undo = ApplyOptions()
undo.reverse = true
try repository.apply(patch, options: undo)
```

Use `apply` to modify, create or delete regular files, including executables.
Each hunk must match the original bytes exactly. The search tries the forward
position first on a tie. Hunks must be ordered and cannot overlap. `ApplySummary`
reports line offsets. A Git header or a pair of `a/` and `b/` paths establishes the
prefix convention. Other paths are literal, including a single path paired with
`/dev/null` when there is no Git header.

Check mode verifies content and path conflicts without writing. It cannot reserve
paths or guarantee later permissions, free space or successful publication. Apply
stages replacements privately and rechecks file stamps at publication. A mismatch
fails with `GitError.staleChange` and triggers rollback. Neither the index nor Git's
object database receives patch contents. The size limit defaults to 8 MiB per side
of each file. Binary patches, renames, copies, mode changes, submodule diffs and
quoted paths are unsupported. SwiftGit runs no filters or hooks.

### Isolate a parallel task

```swift
let branch = try repository.createBranch("agent/fix-parser")
let tree = try repository.createWorktree(at: newDirectory, branch: branch)
let isolated = try Repository(at: tree.path)
```

Choose a new directory with an existing parent. For detached work use
`createWorktree(at:detachedAt:)` with a commit ID. A new checkout starts at the commit
without importing local edits. Check `worktrees()` for `branchName` and `isLocked`.
Checkout supports regular and executable files. Use the same volume for the repository
and linked checkouts. Stop the task and close its editors before calling
`repository.removeWorktree(tree)` from another checkout. Removal refuses dirty, locked
or active checkouts and extra files, including ignored ones. Preserve a detached tip by
creating a branch at it before removal. Removing a worktree keeps its branch.

When the task's commits are ready, fast-forward the working branch and delete the agent
branch, without a Git process:

```swift
// On the checkout that should receive the work, e.g. main:
try repository.mergeFastForward(to: "agent/fix-parser")
try repository.deleteBranch("agent/fix-parser")
```

`mergeFastForward` moves the current branch to a strict descendant tip and checks out the
difference, preserving unrelated staged and unstaged edits exactly as a switch does. An
equal tip is a no-op. Other histories are refused. `deleteBranch` refuses the current branch,
a branch checked out or being rebased in any worktree, and — without `force` — a tip not
merged into HEAD. It removes the loose and packed reference and
leaves `branch.<name>` configuration in place. Deletion briefly locks existing worktree HEADs
and can fail if another checkout is busy. Reflog cleanup is best effort. A
fast-forward rolls back prepared changes on failure before the ref moves.

### Review and undo one session

```swift
let baseline = try repository.snapshot(paths: ["Sources", "Tests"])
// Perform the task, then review both the working and index changes.
let session = try repository.changes(since: baseline)
let review = try repository.diff(since: baseline)
// Only after the user chooses to undo this reviewed session
try repository.restore(baseline, verifying: session)
```

An empty path list covers the whole checkout. Keep the snapshot alive until the task ends.
Only changed working contents need private temporary blobs. The last reference releases
them. The index and HEAD supply existing Git objects. The comparison requires the same
checkout and HEAD and covers regular files including visible untracked files. Use
`diff(since:)` for the working delta because the old bytes may be private to the snapshot.
`session.index` describes staging changes separately. Restoration checks both deltas
before writing. It can remove files created during the session. Changes by other tools
during the session are included too. Use separate worktrees when writers cannot be isolated.

### Undo a set of changes

```swift
// Unstage everything, keeping the working files:
try repository.restore(repository.changes(.staged), in: .index)
// Discard every unstaged edit, keeping what is staged:
try repository.restore(repository.changes(.unstaged).filter { $0.kind != .untracked }, in: .workingTree)
```

The batch overload restores distinct paths in one transaction: one index lock, one index
write for `.index`, and for `.workingTree` every file verified before any is replaced.
A stale selection or a repeated path fails with the whole batch untouched. Untracked
entries are not restorable; remove those files explicitly if that is what you want.

### Stage and commit

```swift
let unstaged = try repository.changes(.unstaged)
if let change = unstaged.first {
    let patch = try repository.patch(for: change)
    if let block = patch.blocks.first {
        try repository.stage(block)
    }
}
```

The example stages the first block. In an app let the user choose the block.
Use `stage(patch.change)` for the entire preview or `stage(selectedChanges)` for one
transaction over distinct paths. An untracked status entry can lack a content ID.
Staging that entry reads its current bytes. Stage the preview's change for a stale-content
check. Refresh the patch after each staged block. Unsupported filters and special files
fail explicitly. A failed batch may leave unreferenced objects for Git to prune.

```swift
let staged = try repository.diff(.staged)
// After reviewing the full staged diff and confirming the identity
let id = try repository.createCommit(message: "Fix parser", author: signature)
let recent = try repository.reflog(limit: 10)
```

The commit includes the **entire index**, including previously staged work.
Construct a `Signature` with name, email, Unix seconds and time zone offset in minutes.
The committer defaults to the author. Initial and detached commits are supported.
Signing, active operations, custom hooks paths and detected executable commit hooks
are rejected. SwiftGit reads repository and configured user settings, without system
configuration or environment overrides. Use Git when policy requires external checks.
For branch history pass a full ref name to `reflog(_:limit:)`.

To rewrite the last commit instead of adding a child, pass `amend: true`. The parents stay
as they are (a merge keeps both), the tree comes from the current index, and an unchanged
tree is allowed so the message alone can be rewritten. An unborn branch is refused.

```swift
let fixed = try repository.createCommit(message: "Fix parser (reviewed)", author: signature, amend: true)
```

To search history, pass a `LogFilter` to `log`. `author` and `message` are case-insensitive
substrings — not git's regexes — and `since`/`until` bound the committer date in Unix seconds,
inclusive at both ends. `limit` counts the commits that match. Date bounds hide commits but
the walk still follows their parents, because commit dates can be skewed; `git log --since`
stops the walk at the cutoff instead.

```swift
var filter = LogFilter()
filter.message = "parser"
filter.since = 1_700_000_000
let recent = try repository.log(limit: 20, matching: filter)
```

### Resolve a conflict or set tracked edits aside

```swift
if let conflict = try repository.conflict(at: "Sources/Parser.swift") {
    // After reviewing the manual edit on disk
    try repository.resolveConflict(conflict, using: .workingTree)
}
```

Read each available version with `blob(_:)` using the ID from `base`, `ours` or `theirs`.
Choosing `.ours` or `.theirs` also replaces the working file. An absent side means
deletion. Manual resolution stages the reviewed bytes, even if markers remain.
Continue the merge or rebase separately with Git.

```swift
let saved = try repository.stash(message: "Parser draft", author: signature)
let stack = try repository.stashes()
// Back on the same clean commit
try repository.applyStash(saved)
```

Stashes save tracked regular files and staging. Untracked files stay in place.
Apply restores both layers and retains the stash. It requires the original base
commit and a clean tracked checkout. Use Git for cross-base merges, stashes with
a third parent, and deleting stash entries.
