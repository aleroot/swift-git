# ``SwiftGit``

Inspect a local Git repository, isolate changes and commit reviewed work.

## Overview

SwiftGit reads and writes local repositories directly. Use worktrees to isolate
parallel tasks, snapshots to review a session, and staging to select changes before
committing. Serialize writes with other tools and editor saves. The library uses
no git executable, libgit2 or network connection.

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
- ``ChangeBlock``
- ``RestoreBlock``
- ``DiffStats``
- ``DiffPreview``
- ``FileScope``
- ``SearchMatch``
- ``RepositorySnapshot``
- ``SessionChanges``
- ``ConflictVersions``
- ``ConflictResolution``
- ``ReflogEntry``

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
