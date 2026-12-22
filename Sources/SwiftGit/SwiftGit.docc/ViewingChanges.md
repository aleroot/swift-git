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

``Repository/changes(_:options:)`` returns the files that differ without reading their content
(beyond what rename detection needs). ``Repository/patch(for:options:)`` computes the hunks of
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

### Options

``DiffOptions`` controls:

- `contextLines`: unchanged lines around each change (3).
- `includeUntracked`: whether untracked files are reported when the working tree is involved.
- `detectRenames`, `renameSimilarityThreshold`, `renameLimit`: pairing of deleted and added files,
  with git's thresholds and its similarity figures.
- `maximumFileSize`: above this size a file is reported without hunks, with `isBinary` set, and
  neither side of it is loaded (8 MiB).
- `maximumDiffSize`: how many bytes of lines `diff` returns; the files after that are listed
  without hunks (32 MiB).

``FilePatch/omission`` tells a file whose hunks were left out, for its size or because it may not
be read, from one that is binary. In ``Diff/unifiedText`` both read `Binary files … differ`, so
check it before handing the text to a language model.

### Large results

`status` needs the same memory whatever the size of the files. What grows with a request is its
result: a diff across thousands of commits holds every changed line of every file. Prefer
`changes` plus `patch` for the files on screen, and give `log` a `limit`.
