# Getting started

Open a repository and ask it what is checked out, what changed and what happened before.

## Overview

A ``Repository`` is opened once and asked as often as needed. This article goes from opening
one to reading its branches and its history; <doc:ViewingChanges> covers status and diffs.

### Opening a repository

Pass the root of a working tree, any directory inside it, or a git directory:

```swift
import SwiftGit

let repository = try Repository(at: projectURL)
```

Keep the instance for as long as you show the repository. It holds no opinion about the state of
the repository, so there is nothing to refresh: every call reads the current references, index
and working tree. What it keeps between calls is what cannot go stale, such as objects it has
read and the commits a history walk has visited.

Calls are synchronous and read the disk. Make them off the main actor:

```swift
let status = try await Task.detached { try repository.status() }.value
```

The calls that can take long (`status`, `changes`, `patch`, `diff`, `log`, `mergeBase`,
`aheadBehind`) stop soon after their task is cancelled and throw ``GitError/cancelled``. They
never return a partial result, and keep nothing half-computed, so cancel freely: for example the
refresh that a newer file-system event made obsolete.

```swift
refresh?.cancel()
refresh = Task.detached { [repository] in
    let status = try repository.status()
    await MainActor.run { show(status) }
}
```

#### In a sandboxed app

Open the repository from a URL your app may read, such as a folder the user picked, after starting
its security-scoped access. The user's `~/.gitconfig` and global ignore file are outside that
folder. Leave them out explicitly:

```swift
let repository = try Repository(at: projectURL, environment: .isolated)
```

### Where am I?

```swift
switch try repository.head() {
case .branch(let name, let tip): print("on \(name)", tip?.abbreviated() ?? "no commits yet")
case .detached(let id): print("detached at \(id.abbreviated())")
}

let state = repository.state()                 // .merge, .rebase, .cherryPick, ... or .none
let branches = try repository.branches(.local)
```

Display the local branches by name and mark the one with `isCurrent`. When the user
selects a row, pass that branch to `try repository.switchBranch(to: selectedBranch)`.
You can also pass a short name such as `"main"`. Refresh the list and status afterwards.
A switch preserves unrelated edits and refuses to overwrite conflicting changes.
Serialize switches with editor saves and other repository writes.

To tell how a branch relates to the branch it tracks:

```swift
if let branch = branches.first(where: \.isCurrent), let upstream = branch.upstream {
    let counts = try repository.aheadBehind(local: branch.tip, upstream: try repository.resolve(upstream))
    print("\(counts.ahead) ahead, \(counts.behind) behind")
}
```

### What happened before?

```swift
let commits = try repository.log(limit: 50)
for commit in commits { print(commit.id.abbreviated(), commit.author.name, commit.summary) }

let history = try repository.log(path: "Sources/App/Main.swift")
let old = try repository.blob(at: "README.md", in: try repository.resolve("HEAD~3"))
```

``Repository/resolve(_:)`` understands branch and tag names, abbreviated IDs and the suffixes
`~N`, `^N`, `^{type}`, `@{upstream}` and `revision:path`.

### Errors

Every throwing call throws a ``GitError``, so a `catch` is exhaustive:

```swift
do {
    let repository = try Repository(at: folderURL)
    _ = try repository.status()
} catch .notARepository {
    // Offer to pick another folder.
} catch .bareRepository {
    // There is no working tree to show.
} catch {
    print(error)   // a GitError: unsupported formats, damaged data, I/O failures
}
```

### Memory

Caches are bounded, and are emptied when the system reports memory pressure. To release them at
a moment of your choosing, for example when the repository's window closes but the instance
lives on, call ``Repository/purgeCaches()``.
