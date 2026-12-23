import Darwin
import Foundation

/// Link-free path checks for reading inside another app's store.
///
/// `lstat` on a full path only refuses a link in the *last* component; a
/// link anywhere above it is still followed. Every read an adapter makes by
/// joining components under its store goes through here instead: each
/// component from a trusted base down to the target is `lstat`-ed on its own,
/// every intermediate one must be a real directory, and the target must be a
/// regular file (or a real directory). Any link, any `..`, any missing piece
/// refuses. The base itself is checked too; what lies above it (the user's
/// home, Darwin's `/var` → `/private/var`) is trusted, as the index's own
/// containment check trusts it.
public enum SessionPathGuard {
    public enum Leaf: Sendable {
        case file
        case directory
    }

    /// `base/components…` when every step is link-free and the last one is
    /// `leaf`; `nil` otherwise.
    public static func resolve(_ base: URL, _ components: [String], leaf: Leaf = .file) -> URL? {
        guard isRealDirectory(base.path) else { return nil }
        var url = base
        for (index, component) in components.enumerated() {
            guard !component.isEmpty, component != ".", component != "..", !component.contains("/") else {
                return nil
            }
            url = url.appendingPathComponent(component)
            let isLast = index == components.count - 1
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            let type = info.st_mode & S_IFMT
            if isLast {
                guard type == (leaf == .file ? S_IFREG : S_IFDIR) else { return nil }
            } else {
                guard type == S_IFDIR else { return nil }
            }
        }
        return url
    }

    /// Whether `target` lies strictly below `base` and every component from
    /// `base` down to it is link-free (see `resolve`).
    public static func isUnlinked(_ target: URL, below base: URL, leaf: Leaf = .file) -> Bool {
        let baseComponents = base.standardizedFileURL.pathComponents
        let targetComponents = target.standardizedFileURL.pathComponents
        guard targetComponents.count > baseComponents.count,
              Array(targetComponents.prefix(baseComponents.count)) == baseComponents
        else { return false }
        return resolve(base, Array(targetComponents.dropFirst(baseComponents.count)), leaf: leaf) != nil
    }

    /// Whether `target` can be read link-free from the directory that holds
    /// `anchor` — a provider's store path relative to the home, such as
    /// `[".cursor", "projects"]` — down: the anchor's own components and
    /// everything below them are `lstat`-ed one by one. The last occurrence
    /// of the anchor in `target`'s path is the one used; a path without it
    /// is refused.
    public static func isUnlinked(_ target: URL, belowAnchor anchor: [String], leaf: Leaf = .file) -> Bool {
        let components = target.standardizedFileURL.pathComponents
        guard !anchor.isEmpty, components.count > anchor.count else { return false }
        var start: Int?
        for index in stride(from: components.count - anchor.count, through: 1, by: -1)
            where Array(components[index..<index + anchor.count]) == anchor {
            start = index
            break
        }
        guard let start else { return false }
        let base = URL(fileURLWithPath: NSString.path(withComponents: Array(components.prefix(start))))
        return resolve(base, Array(components.dropFirst(start)), leaf: leaf) != nil
    }

    /// `url`'s ancestor `levels` up.
    public static func ancestor(of url: URL, levels: Int) -> URL {
        var out = url
        for _ in 0..<levels { out = out.deletingLastPathComponent() }
        return out
    }

    /// Normalize Darwin's top-level aliases without resolving links inside a store.
    static func pathComponents(_ url: URL) -> [String] {
        var components = url.standardizedFileURL.pathComponents
        if components.count > 1, ["var", "tmp", "etc"].contains(components[1]) {
            components.insert("private", at: 1)
        }
        return components
    }

    private static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }
}
