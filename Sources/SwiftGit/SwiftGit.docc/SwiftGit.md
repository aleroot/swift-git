# ``SwiftGit``

The read side of git: status, diffs, branches and history of a repository on disk.

## Overview

SwiftGit reads git repositories directly. It answers what a change viewer or a coding agent asks
of a repository (which branch is checked out, what is staged, edited and untracked, how two
states differ line by line, what happened before) and it never writes to one or talks to a
remote. There is no `git` binary, no libgit2 and no network code behind it.

```swift
import SwiftGit

let repository = try Repository(at: projectURL)

let status = try repository.status()
let diff = try repository.diff(.workingTree())
print(diff.unifiedText)
```

``Repository`` is the entry point. Open one per repository and keep it: it is `Sendable`, every
call reflects what is on disk at that moment, and a repository that is kept open answers faster
than one that was just opened.

## Topics

### Essentials

- <doc:GettingStarted>
- ``Repository``
- ``GitError``

### Status and changes

- <doc:ViewingChanges>
- ``Status``
- ``StatusEntry``
- ``Conflict``
- ``FileChange``
- ``FileVersion``
- ``DiffTarget``
- ``DiffOptions``

### Line-level diffs

- ``Diff``
- ``FilePatch``
- ``Hunk``
- ``DiffLine``

### Branches and references

- ``Head``
- ``Branch``
- ``Reference``
- ``Remote``
- ``Worktree``
- ``RepositoryState``

### History and objects

- ``Commit``
- ``Signature``
- ``Tree``
- ``TreeEntry``
- ``Tag``
- ``RawObject``
- ``ObjectHeader``
- ``ObjectID``
- ``ObjectType``
- ``FileMode``
- ``HashAlgorithm``
