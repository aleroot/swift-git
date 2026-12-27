# Compatibility

What swift-git reads, what it leaves out, and where its answers differ from the `git` command.

## What it reads

| Area | Supported |
|---|---|
| **Objects** | loose objects, packs (version 1 and 2 indexes, offset and reference deltas), alternates, SHA-1 and SHA-256, commit-graph files and chains |
| **References** | loose references, `packed-refs`, symbolic references, detached and unborn `HEAD` |
| **Layout** | normal and bare repositories, linked worktrees, submodule git directories, `core.worktree`, shallow clones |
| **Index** | versions 2, 3 and 4, the cache tree, conflicts, intent-to-add, assume-unchanged, skip-worktree |
| **Working tree** | `lstat` comparison with racy-entry handling (`core.checkStat`, `core.trustCTime`), `.gitignore`, `info/exclude` and the global excludes file, `core.ignoreCase`, `core.precomposeUnicode`, `core.fileMode`, `core.symlinks`, submodule state with `submodule.<name>.ignore` and `diff.ignoreSubmodules`, nested repositories and worktrees as single untracked entries |
| **Conversion** | `core.autocrlf`, the `text`, `eol`, `crlf` and `ident` attributes, Git LFS pointers (`filter=lfs`): files are compared in the form git stores them in |
| **Attributes** | `.gitattributes` in every directory, `info/attributes`, the user's attributes file; `binary`, `diff`, `-diff` and a driver declared `diff.<driver>.binary` decide whether a file gets a text diff (never for a symlink, as in git) |
| **Diff** | Myers' algorithm in linear space, git's hunks, rename detection with git's pairs and similarity figures, binary detection, unified output with git's path quoting and unambiguous abbreviated IDs |
| **History** | log in commit-date order, the history of a path with git's simplification, author/message/date filters on log, merge base, ahead/behind counts that survive skewed commit dates |
| **Revisions** | names, abbreviated IDs, `~N`, `^N`, `^{type}`, `@{upstream}`, `revision:path` |

Configuration comes from the user's and the repository's files and what they include (`include`,
`includeIf` with `gitdir` and `onbranch`); the system-wide file is not read.

A file that may not be read counts as modified, as in git; its patch has no hunks and
`omission` set to `.unreadable`.

Reftable reference storage, split indexes, sparse indexes and unknown repository extensions raise
`GitError.unsupported` rather than give wrong answers. A missing object of a partial clone raises `GitError.objectNotFound`.

Not applied: content filters that run a program (`filter` drivers other than LFS,
`working-tree-encoding`), user-defined attribute macros, `includeIf` with `hasconfig`,
replace references and grafts. An fsmonitor hook is not asked which files changed: the files are
looked at. Not produced: function names in hunk headers, copy detection.

`Repository.blame` follows whole-file renames and merge parents. It uses the library's
diff alignment, so repeated lines can have a different origin from Git. It does not
track moved or copied blocks. Supply editor bytes in repository form to
`Blame.applying(contents:)`. Both calls reject binary files and inputs over 100,000
lines or the configured diff file limits. Ranges are one-based and exclude the
upper bound. A nil commit ID identifies a local edit.

## Where it differs from the `git` command

- git refuses to run when configuration files include each other in a circle. swift-git stops
  following them after ten levels.
- `git status` calls a file modified as soon as its size differs from the one in the index, even
  when `git diff` then shows nothing (a file rewritten with other line endings, typically).
  swift-git compares the content and reports such a file as unchanged, as `git add` would find it.
- `git diff` leaves out a submodule whose only change is untracked files inside it, while
  `git status` lists it. swift-git lists it in both.
- A change of up to a few hundred lines is always shown in its shortest form, as
  `git diff --minimal` shows it. On larger rewrites both git and swift-git stop looking for the
  shortest form, and may stop at different, equally valid diffs.
- Where a block of added or removed lines could sit in more than one place (an added blank line
  among blank lines), git moves it by its indentation heuristic and swift-git leaves it where the
  diff found it. The lines and their counts are the same.
- A path with an unresolved conflict is diffed between "our" side and the file on disk; `git diff`
  shows only `* Unmerged path`.
- A tree object holding the same name twice (only a damaged or hand-made tree does) is read
  entry by entry; git merges the duplicates.
- A tracked path whose name is too long for the file system to create is reported deleted; git
  says nothing about it.
- `unifiedText` is a Swift `String`: bytes of a file that are not UTF-8 appear as U+FFFD. Paths
  are written as with `core.quotePath=false`, UTF-8 as is, and abbreviated IDs as with
  `--abbrev=7`: seven characters, more when needed to be unambiguous.

## Writes

SwiftGit supports selective staging, restore of one change or a whole batch, session rollback,
local branch creation, switching, deletion and fast-forward merges, linked worktrees, unsigned
commits and amends, unified-patch application, conflict resolution and tracked stashes.
See [Agent workflows](USAGE.md#agent-workflows) for examples and safety constraints.

| Operation | Scope |
|---|---|
| Stage | Regular files, executable bits, additions, deletions and individual text blocks. Select both paths of a move from the unstaged list. |
| Restore | One change, one block or a batch of distinct paths, in one transaction per batch. Working tree from the index, index from HEAD. |
| Apply | Git-style unified patches on working files: modification, creation, deletion, exact context with line-offset search, check and reverse. Leaves the index and object store untouched. Refuses binary patches, renames, copies and mode changes. |
| Branches and worktrees | Existing commits and local branches. Creation, deletion (loose and packed refs, with the branch reflog) and fast-forward of the current branch. No remote tracking setup. Changed checkout files must be regular files. |
| Snapshot | Temporary, scoped to one checkout and HEAD. Includes visible untracked regular files. Private blobs are removed when the snapshot is released. |
| Commit | Entire index, initial, single-parent or amend (parents kept, message-only allowed). No signing, hooks or merge continuation. |
| Reflog | HEAD or a full ref name. Commit, amend and stash writes use explicit signatures. Branch creation, switching and fast-forward use a configured identity when available. Deletion attempts to remove the branch log under the ref lock. |
| Conflict | Regular files and deletions. The caller must review the resolution and finish the operation separately. |
| Stash | Save tracked changes, list entries and apply a two-parent stash on its original clean base, retaining the stash. |

Use Git for external filters, unsupported conversions, signing policies and network operations.
A multi-file operation requires a filesystem with exclusive rename and exchange support.
It can fail across volumes. On disk, recovery from process termination may require manual
inspection of temporary files and locks.
