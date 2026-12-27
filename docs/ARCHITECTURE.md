# Architecture

`SwiftGit` is one module for local git repositories. `Repository` is the
only public entry point; it is `Sendable`, its methods are synchronous, and every error is a
`GitError` (typed throws throughout). There are no third-party dependencies: SHA-1 and SHA-256
come from CryptoKit and zlib compression and inflation from the system's libz, each behind one file.

## Layers

```text
Repository            the facade: status, changes, patch, diff, restore, log, branches, objects
├─ History            CommitGraph (log, path history, merge base, ahead/behind), RevisionParser
├─ Diff               SnapshotDiffer, TextDiff, MyersDiff, RenameDetector, ContentLoader, UnifiedFormat
├─ WorkingTree        WorkingTreeScanner, StatCache            Ignore: IgnoreRules, Glob
├─ Attributes         AttributeRules, WorkingTreeFilter, LineEndings
├─ Index, Config      GitIndex (entries, cache tree), GitConfig
├─ References         ReferenceStore (protocol) ← FilesReferenceStore
├─ ObjectStore        ObjectStore (protocol)    ← LooseObjectStore, PackFile, ObjectDatabase; CommitGraphFile;
│                     SortedNames
├─ Objects            Commit, CommitNode, Tree, TreeCursor, Tag, Signature, FileMode
└─ Core               ObjectID, OwnedBuffer, MappedFile, FileDescriptor, FileSystem, AtomicFile,
                      DirectoryListing, Inflater, Digest, Parallel,
                      Cancellation, BoundedCache, Lazy, StackGuard, MemoryPressureRelief
```

Each layer depends only on the ones below it. `ObjectStore` and `ReferenceStore` are protocols:
a reftable reader, a multi-pack index or a writable store is another conformance, and nothing
above changes. `Inflater` and `Digest` are the only code that touches libz and CryptoKit.

## The three snapshots

A repository has three kinds of state that can be compared: trees in the object database, the
index, and the files on disk. All three keep their entries in the same order, by path, a
directory sorting as if its name ended in a slash. Every comparison is therefore a walk of two
sorted sequences side by side, and none of them builds a table of all files:

- **Tree against tree** (`SnapshotDiffer`): two `TreeCursor`s read the stored trees in place.
  Subtrees with equal IDs are skipped without being read.
- **Tree against index** (`SnapshotDiffer`): a directory of the index is a range of positions.
  When the index's cache tree records that a range amounts to the very tree it is compared with,
  the range is skipped: with nothing staged, "what is staged" is one comparison of two IDs.
- **Index against working tree** (`WorkingTreeScanner`): described below.

`status` is the second and the third. "Everything uncommitted" (`.workingTree(base:)`) is the
same two results merged by path. Changes come out sorted, so merging is a single pass.

## Index

`GitIndex` maps the `index` file and reads entries in place. Parsing records where each entry's
fixed fields and path are, sixteen bytes per entry, and checks that entries are sorted, since
everything above addresses directories as ranges and finds their ends by galloping search.
Version 4 paths are prefix-compressed and are expanded once into one buffer. The cache-tree
extension is kept as a flat pre-order array. Split and sparse indexes change the meaning of the
entries and are refused.

## Working tree

Reading the working tree is where a status spends its time, and where swift-git differs most from
git. git answers "which tracked files changed" with one `lstat` per index entry, and "which files
are untracked" with a separate `readdir` walk. `WorkingTreeScanner` makes one pass:

1. A directory is read with `getattrlistbulk`, which returns the names of its entries together
   with what `lstat` would say about each (`DirectoryListing`). A portable `readdir` and `fstatat`
   path covers file systems that lack the call.
2. The listing is matched by name against the directory's range of the index, through a small
   hash table that is rebuilt per directory. Tracked files whose `lstat` data equals the index are
   done. Names on disk without an entry are untracked candidates. Entries without a name on disk
   are asked for individually, so that the file system, not the library, decides whether a name
   spelled differently (letter case, Unicode normalisation) is the same file.
3. Subdirectories become work for the next round. The directories of one level of the tree are
   read in parallel, each worker with its own scratch memory and results.

Ignore rules are only consulted for names that are not tracked, and whether a directory is itself
ignored is only worked out when it turns out to contain such a name. Where untracked files are not
wanted at all, a directory with few tracked files is not listed: one `lstat` per file is cheaper
than opening it.

Files whose `lstat` data does not match are hashed, in parallel and in pieces, in the form git
would store them (`WorkingTreeFilter`: line endings, LFS pointers). git has to do this on every
`status`, because it cannot record the result without staging the file. `StatCache` keeps the
hash for as long as size, timestamps and inode of the file stay the same, and never for a file
modified in the last two seconds, whose timestamps may not move on the next write.

## Objects

`ObjectID` holds the 20 or 32 bytes of a name inline, in memory order, so that it is read with a
fixed-size copy and compared as integers; its hash is its first word.

`PackFile` maps the pack and its index. A lookup narrows by the fanout table and compares the
first eight bytes of names as one integer. Whole objects are inflated straight into their final
storage; a delta is inflated into scratch memory and applied in one pass. Rebuilt delta bases are
kept per pack, including trees and commits that were themselves the request, because the next
version of a directory is usually stored as a delta against the one just read. Sizes above 16 MiB
are a claim until the stream has produced that much, so a corrupt header cannot make the library
allocate gigabytes.

`ObjectDatabase` puts packs, loose objects and alternates behind one `ObjectStore`, with a
bounded cache of recent objects. A damaged copy of an object is passed over for
another one, and a delta whose base has to be looked up outside its pack may only do so a few
times over, so crafted packs cannot send a read in circles. It re-lists a pack directory when an object is missing and the
directory has changed, which is how repacking by a running git is picked up; mappings of deleted
packs stay valid until they are released.

`CommitGraphFile` reads git's commit-graph (a single file or a chain). When a repository has one,
walking history inflates no commits at all.

## History

Walks need a commit's tree, parents and date, not its author or message. `CommitNode` is that,
taken from the commit-graph or parsed from the first few hundred bytes of the commit, and
`ObjectDatabase` remembers the nodes it has produced: commits never change. `CommitTable` gives each
commit of a walk a slot, for `log` and for the count below alike.

Which commit comes next is only known once this one is read, so a walk by itself keeps one core busy.
But git packs commits next to each other, newest first, and its reverse index lists objects in that
order. Once a walk has passed 512 commits, `ObjectDatabase.readAhead` decodes the blocks of
commits that follow on several cores. It is a guess and only that: the IDs come from the pack index,
a wrong or missing reverse index costs time and not correctness, no block is read twice, and none
before the walk has caught up with what was read ahead. `log` decodes authors and messages in a second,
parallel pass, once the walk has decided which commits to list.

Merge bases and ahead/behind counts come from one walk that colours the ancestors of both
commits, newest first, until everything left to visit is shared. Commit dates can be wrong, so
the walk continues while a commit already counted could still turn out to be shared.

The history of a path follows git's simplification: a commit that has the path exactly as one of
its parents has it is left out, and only that parent is followed. `PathLookup` remembers what the
path names in each directory tree it has searched, so a commit that did not touch the directories
above the path costs one lookup of the root tree.

## Diff

`TextDiff` first sets aside the lines both versions start and end with, by comparing bytes eight
at a time. A pure insertion or deletion needs no matching. For other edits, the smaller
remaining sequence gets an open-addressing table in a noncopyable `UniqueArray<UInt32>`.
Each occupied slot holds the first occurrence of a line as a one-based position. A lookup
checks the original bytes for equality. Lines exclusive to the other side get ID zero and
can never match. When no lines match, the whole middle is one replacement.

`MyersDiff` works in linear space over those integers. It sets aside lines that occur on only
one side and, past a search depth of at least 256, takes the split that reaches furthest.
Only lines that appear in a hunk are decoded.

`RenameDetector` works in git's three steps and scores on git's scale, which is what makes its
pairs and percentages agree with `git diff -M`. Fingerprinting the files and scoring every added
file against every deleted one run in parallel.

`diff(_:)` builds the patches of different files on different cores, and `unifiedText` writes
them the same way.

## Applying patches

`UnifiedPatch` reads one file section at a time. It decodes the next line on
demand and keeps each hunk as two byte sequences. The matcher advances a cursor
through the original file, searching outward from each expected line and trying
the forward candidate first. Consumed ranges stay behind the cursor. The output
consists of unchanged spans interleaved with replacement bytes.

Check and apply share path, size and preimage validation. Only apply prepares
replacements in the private `FileTransaction` directory. The transaction verifies
the original file stamps before installation and saves preimages until all
replacements succeed. The patch never goes through the object database.

## File search

`FileSearch` reads paths from `enumerateFiles` in bounded batches. Each worker
scans a single file, and the caller combines results in path order before
requesting another batch. Searches with context use one file at a time and
cache up to 256 decoded context lines per file. The result size still depends
on line length, context and the requested limit.

## Patterns

Ignore and attribute patterns are compiled once per file. Plain names and `*.extension` are
compared directly. Everything else is a `Glob`: a list of elements (a byte, a set of bytes, a
star, "any number of directories") that is matched by advancing a set of text positions through
the elements, all alternatives at once. Its cost is bounded by pattern length times text length
for every pattern, so a hostile `.gitignore` cannot make it backtrack.

## Concurrency and memory

`Repository` can be called from any number of tasks. State that is shared is immutable (mapped
files, the parsed index of one call) or behind a `Mutex` (caches, the pack list). Parallel loops
go through `Parallel.map`, whose items return their result, or `Parallel.forEach`, where each item
writes only to its worker's scratch.

Long calls stop when their task is cancelled (`Core/Cancellation.swift`). The API is synchronous,
so on the caller's thread `Task.isCancelled` answers; `Parallel.forEach` hands its worker threads,
which run outside any task, the caller's task through a thread-specific token, stops claiming items
once it is cancelled, and throws `GitError.cancelled`. Loops check at points where nothing is left
half-done: per directory, tree, file, 256 KiB of a file and 16 commits. Each public operation runs
inside `Cancellation.run`, which turns any outcome of a cancelled call into `.cancelled`: work that
treats failures as optional (a submodule, a damaged pack recovered elsewhere) may have mistaken
the cancellation for one. Caches store only finished values, and the stat cache checks once more
before storing a hash.

Caches are bounded and do not track recency: `BoundedCache` drops the older half of what it holds,
and what is dropped is freed outside the lock. History walks bypass it for commits they need once.
What caches hold is cheap to read again. `MemoryPressureRelief` empties them when the system reports memory pressure.
Recursion over trees checks the remaining stack (`StackGuard`), so a tree nested thousands of
levels deep raises an error instead of overflowing.

## Memory safety

A repository is input from elsewhere, and most of it is read in place. The rules that keep this
safe are enforced by types where Swift allows it:

- **One owner.** Memory and files that need releasing belong to types that cannot be copied:
  `OwnedBuffer`, `FileDescriptor`, `Inflater`, `MyersDiff` and the line index’s `UniqueArray`.
  They release what they own when they go out of scope, on error paths too. `Digest` cannot be
  copied either, and `finalize` consumes it.
- **Borrowed views.** A function that only looks at bytes takes a `Span<UInt8>`, which the compiler
  keeps from outliving the bytes, and which checks its bounds in optimised builds. Arrays lend
  their bytes through `Array.span` without copying them.
- **Checked files.** `MappedFile` hands out integers, IDs and ranges, never its address, and
  refuses to read outside the file. Parsers still validate what a file claims and throw: the check
  turns a case they missed into a stop instead of a read of foreign memory.

Three things are left to care, each documented where it is. Names from an index, a tree or a
directory listing point into their source (`GitIndex.Child`, `RawTreeEntry`,
`DirectoryListing.name`), as do the lines of a `TextDiff`: Swift can only tie a stored or returned
view to its source with the experimental `Lifetimes` feature. `Parallel` lets its items write to
one array, each its own element. And the search loops of `MyersDiff` skip bounds checks in
optimised builds, which takes 4% off the CPU time of a diff across 5,000 commits; debug builds
check them.

## What is checked, and how

The installed `git` is the oracle. Unit tests build fixtures with it and compare; the
`RealRepositoryTests` do the same on repositories named by `SWIFTGIT_REAL_REPOS`: every object
read back and hashed, status, per-commit diffs and renames, changes across thousands of commits,
path histories, merge bases and counts. `IgnoreRuleTests` generates random ignore files and
compares with `git status`. `DamagedRepositoryTests` corrupts each file of a repository and runs
every operation; `ConcurrencyTests` reads from eight tasks while git rewrites the repository.
`CancellationTests` cancels status and diff at moments spread over their run, on emptied caches,
and checks each attempt ends cancelled or right and leaves the next call right.

`CorpusTests` takes the widest view: `CorpusBuilder` runs about 330 of git's own test
scripts, SHA-1 and SHA-256, and snapshots the repositories they leave behind (23,215), and the
suite compares the library with git on each. `UnusualRepositoryTests` covers the most telling of
those states with small repositories, each naming the git script about the same behaviour.

No source or test file of git is part of the package. git's own table of glob cases is read from
a checkout of git at test time when `SWIFTGIT_GIT_SOURCE` names one.

## Restore

Both restore destinations take Git’s exclusive
`index.lock` and validate the index checksum and extensions before using a reviewed change.
A working tree restore checks the staged entry,
streams the working bytes through the object hash and publishes a sibling temporary file
by rename. A block restore borrows the replacement bytes from the indexed blob.

An index restore checks each affected path against HEAD and the index.
Unchanged runs go from the mapped index
to the lock file. Entries with ambiguous timestamps have their cached sizes cleared in
64 KiB batches. Version 4 needs a new path prefix only for the following entry.
The writer keeps resolve-undo records, drops derived caches and rejects unknown extensions.
A partial unstage streams a new loose blob through libz and syncs it before publishing the index.
An interrupted write can leave an unreachable blob, which Git can prune.

## Branch switching

`Repository.switchBranch` holds `index.lock` and `HEAD.lock`. It compares the two
commit trees, checks affected paths against the index and hashes their working files.
It writes one verified blob at a time to a private directory under the worktree’s Git
directory. Unrelated index entries pass through the restore writer unchanged.

Renames with exclusive creation or swap keep the old files for rollback. The index
follows the working files. After rechecking the references, the switch publishes
symbolic HEAD last. Failure before that point reverses the renames in reverse order.
