# ``SwiftGit``

Inspect a local git repository and restore reviewed changes.

## Overview

SwiftGit reads git repositories directly. Only explicit restore operations write to disk.
Use them to discard an unstaged edit or to unstage a change. The library uses no git
executable, libgit2 or network connection.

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
- ``RestoreTarget``
- ``RestoreBlock``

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
