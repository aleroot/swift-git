# Viewing changes

List the files that differ between two states, and the lines that differ in each.

## Overview

Changes are found in two steps: which files differ between two states, and which lines differ
in a file. A view that lists files and expands one at a time only ever pays for the second step
on the files it shows.

### Status

``Repository/status(options:)`` reports every path that differs from the last commit, the way
`git status` does: what is staged for it, what changed since, and whether it is in conflict.

```swift
let status = try repository.status()
for entry in status.entries {
    if let conflict = entry.conflict {
        print("conflict (\(conflict)):", entry.path)
    } else if entry.isUntracked {
        print("untracked:", entry.path)
    } else {
        print(entry.staged?.kind.rawValue ?? "-", entry.unstaged?.kind.rawValue ?? "-", entry.path)
    }
}
```

A renamed file is one entry whose change has kind `.renamed` and an `oldPath`. A submodule is one
entry too: modified when it is at another commit than recorded, or when its own working tree has
uncommitted changes.

### Choosing what to compare

A ``DiffTarget`` names two states:

| Target | Compares | Like |
|---|---|---|
| `.unstaged` | index → working tree | `git diff` |
| `.staged` | `HEAD` → index | `git diff --cached` |
| `.workingTree(base:)` | a commit (default `HEAD`) → working tree | `git diff HEAD` |
| `.commit(id)` | first parent → commit | `git show` |
| `.between(old, new)` | any two commits or trees | `git diff old new` |

To show what a branch has done since it left `main`, uncommitted work included, compare the
working tree with the merge base:

```swift
let main = try repository.resolve("main")
if let tip = try repository.head().commitID, let base = try repository.mergeBase(main, tip) {
    let changes = try repository.changes(.workingTree(base: base))
}
```

### Files first, lines on demand

``Repository/changes(_:options:)`` lists changes without building hunks. It can read files
to verify edits or detect renames. ``Repository/patch(for:options:)`` computes the hunks of
one of them. A list that shows files and expands one at a time never pays for the others:

```swift
let changes = try repository.changes(.workingTree())
let patch = try repository.patch(for: changes[0])
for hunk in patch.hunks {
    print(hunk.header)
    for line in hunk.lines { print(line.oldNumber ?? 0, line.newNumber ?? 0, line.kind, line.text) }
}
```

``Repository/diff(_:options:)`` does both for every file, on several cores, and
``Diff/unifiedText`` renders the result in `git diff` format, which is also a compact way to hand
a change to a language model.

### Refreshing a change viewer

After the editor saves a known tracked file, ``Repository/unstagedChanges(forTrackedPaths:)``
reads the current index and checks the requested paths against disk. Pass exact
repository-relative paths from the index. A path absent from the result has no tracked
unstaged change. New untracked files and directory contents require a full refresh.

```swift
let edits = try repository.unstagedChanges(forTrackedPaths: ["Sources/App.swift"])
let preview = try repository.diff(for: edits)
```

For several expanded rows, pass the corresponding changes from the current list to
``Repository/diff(for:options:)``. The patches share a budget and follow the order you pass.
This also works for a selection from `changes(.workingTree())` when you want staged and
unstaged edits combined. A selection keeps the original paths, modes and base versions.
Reload the list when files move, the index changes or a branch switches.

### Options

``DiffOptions`` controls:

- `contextLines`: unchanged lines around each change (3).
- `includeUntracked`: whether untracked files are reported when the working tree is involved.
- `detectRenames`, `renameSimilarityThreshold`, `renameLimit`: pairing of deleted and added files,
  with git's thresholds and its similarity figures.
- `maximumFileSize`: above this size a file is reported without hunks, with `isBinary` set, and
  neither side of it is loaded (8 MiB).
- `maximumFileLines`: skip line matching when either version exceeds the limit (default unlimited).
- `maximumDiffSize`: how many bytes of lines `diff` returns; the files after that are listed
  without hunks (32 MiB).

``FilePatch/omission`` tells a file whose hunks were left out, for its size or because it may not
be read, from one that is binary. In ``Diff/unifiedText`` both read `Binary files … differ`, so
check it before handing the text to a language model.

### Large results

`status` needs the same memory whatever the size of the files. What grows with a request is its
result: a diff across thousands of commits holds every changed line of every file. Prefer
`changes` plus `patch` for the files on screen, and give `log` a `limit`.

### Restore a file or a block

After confirmation, pass the change from ``StatusEntry/unstaged`` to
`repository.restore(change, in: .workingTree)` to discard the edits on disk.
Pass the change from ``StatusEntry/staged`` to `repository.restore(change, in: .index)`
to unstage it and keep the working file.

For a partial restore, pass the selected element of ``FilePatch/restoreBlocks`` in place
of the change. Each block contains a run of additions and deletions between context lines.
Refresh the preview after a restore or a stale change error. Serialize saves with restores
and check for unsaved editor buffers before writing to the working tree.
