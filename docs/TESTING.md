# Testing

```bash
swift test                # debug
swift test -c release     # optimized code, including the glob latency budget
swift test --sanitize=thread
swift test --sanitize=address

# Cross-check real repositories as well; nothing is written to them.
SWIFTGIT_REAL_REPOS=/path/to/repository:/path/to/another swift test -c release
# Run git's own table of glob patterns, read from a checkout of git's sources.
SWIFTGIT_GIT_SOURCE=/path/to/git swift test --filter GlobTests

# Compare with git on every repository git's own test suite leaves behind (see below). The
# corpus is built from the git checkout on the first run, and reused afterwards.
SWIFTGIT_CORPUS=/tmp/corpus SWIFTGIT_GIT_SOURCE=/path/to/git swift test -c release --filter CorpusTests
```

The suite uses Swift Testing and the installed `git`. Fixtures are built with git and results are
compared with `git status`, `git diff`, `git diff --numstat --minimal`, `git diff -M
--name-status`, `git log -- path`, `git rev-list`, `git merge-base`, `git cat-file` and, for
generated patches, `git apply`. Randomly generated working trees and `.gitignore` files are
checked against `git status`, state after state. Damaged index, pack, commit-graph and reference
files are fed to every operation, and readers run on many threads while git commits, repacks and
switches branches underneath them. The suite is clean under the thread and address sanitizers.

## git's own test suite as a corpus

git's test scripts put repositories through every state their authors thought worth testing:
renames, conflicts of every kind, CRLF and attribute matrices, submodules, worktrees, sparse
checkouts, damaged packs, shallow and partial clones, SHA-256. `CorpusTests` builds git from a
checkout you provide, runs about 330 of those scripts for SHA-1 and SHA-256 repositories, and keeps
a copy-on-write snapshot of each script's repositories as its tests pass: 23,215 repositories. It
then compares swift-git with git on every one of them: objects, `HEAD`, branches and tags,
revision expressions, log, the history of paths, merge bases and ahead/behind counts, the changes
and patch text of the newest commits, status, and the unstaged, staged and `HEAD` diffs. Every disagreement goes to a report.

In a full run, 23,153 of the 23,215 repositories agree with git on everything compared. The
other 62 come from six of git's scripts, and each is a difference listed in
[COMPATIBILITY.md](COMPATIBILITY.md): where an added or removed block is placed (t4061, t7502, t4051, t6406, about git's indentation heuristic),
trees holding a name twice (t4058) and a name too long to create (t3006). Nothing disagreed in
objects, references, revisions, history, merge bases, ahead/behind counts or the files a commit
changed. Repositories git itself refuses, histories rewritten by replace references or grafts,
and working trees described by an fsmonitor hook are skipped (about 400). The run takes about an hour.

swift-git shares no source or test files with git, which is licensed under the GPL: git is the
oracle the tests run, not a part of the package. The corpus is generated on your machine, from
your checkout of git, and never added to this repository.

## GitHub Actions

CI uses one `xcode-27` runner. If GitHub cannot assign a runner, retry from the Actions
tab. The repository variable `SWIFTGIT_RUNNER` can select an available compatible runner.
Builds use the package’s macOS 27.3 minimum. When the Xcode 27.3 SDK is installed on
macOS 27.0–27.2, CI lowers the minimum in the temporary checkout to 27.0 after the
build so the test executables can run. Run the tests on 27.3 or later for validation
with the shipping deployment target.
