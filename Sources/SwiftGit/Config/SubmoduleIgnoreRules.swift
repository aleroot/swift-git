/// How much of a submodule's state diffs and status leave out: git's `ignore` setting,
/// from `.gitmodules`, overridden by `submodule.<name>.ignore` and defaulting to
/// `diff.ignoreSubmodules`.
struct SubmoduleIgnoreRules: Sendable {
    enum Level: Int, Comparable, Sendable {
        /// Everything counts: a new commit, changed files, untracked files.
        case none
        /// Untracked files inside the submodule do not make it modified.
        case untracked
        /// Only the commit it is at counts, not uncommitted changes inside it.
        case dirty
        /// Diffs never show it, and status only shows a commit change already staged.
        case all

        init?(_ value: String?) {
            switch value?.lowercased() {
            case "none": self = .none
            case "untracked": self = .untracked
            case "dirty": self = .dirty
            case "all": self = .all
            default: return nil
            }
        }

        static func < (lhs: Level, rhs: Level) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private var byPath: [String: Level] = [:]
    private var fallback = Level.none

    /// - Parameter modules: the working tree's `.gitmodules`, if any.
    init(configuration: GitConfig, modules: GitConfig?) {
        fallback = Level(configuration.string("diff", "ignoresubmodules")) ?? .none
        guard let modules else { return }
        for name in modules.subsections(of: "submodule") {
            guard let path = modules.string("submodule", "path", subsection: name),
                let level = Level(configuration.string("submodule", "ignore", subsection: name))
                    ?? Level(modules.string("submodule", "ignore", subsection: name))
            else { continue }
            byPath[path] = level
        }
    }

    var isEmpty: Bool { byPath.isEmpty && fallback == .none }

    func level(for path: String) -> Level {
        byPath[path] ?? fallback
    }

    /// Leaves out submodules diffs never show. A submodule replaced by a file, or the other way
    /// round, is a change of the file as well, and stays.
    func filter(_ changes: [FileChange]) -> [FileChange] {
        guard !isEmpty else { return changes }
        return changes.filter { change in
            let isSubmodule = [change.old, change.new].allSatisfy { $0 == nil || $0?.mode.kind == .gitlink }
            return !isSubmodule || level(for: change.path) != .all
        }
    }
}
