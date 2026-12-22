import Foundation

extension URL {
    /// Resolves symlinks on the URL when it exists, or on its deepest existing
    /// ancestor directory when the leaf (or parent) was not created yet or has
    /// already been unlinked, so both cases give the same path.
    ///
    /// Uses `.standardized` (lexical) rather than `.standardizedFileURL`. On
    /// physical iOS devices `/var` is a symlink to `/private/var`, and
    /// `.standardizedFileURL` strips `/private` only for paths that currently
    /// exist on disk, so a file would get another path after its removal.
    nonisolated func canonicalFileURL(fileManager: FileManager = .default) -> URL {
        let standardized = self.standardized
        guard standardized.isFileURL else { return standardized }
        if fileManager.fileExists(atPath: standardized.path) {
            return standardized.resolvingSymlinksInPath().standardized
        }
        var current = standardized
        var trailingComponents: [String] = []
        while current.path != "/" {
            let component = current.lastPathComponent
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            trailingComponents.append(component)
            current = parent
            if fileManager.fileExists(atPath: current.path) {
                var resolved = current.resolvingSymlinksInPath()
                let reversed = Array(trailingComponents.reversed())
                for (index, trailing) in reversed.enumerated() {
                    let isLast = index == reversed.count - 1
                    resolved.appendPathComponent(
                        trailing,
                        isDirectory: isLast ? standardized.hasDirectoryPath : true
                    )
                }
                return resolved.standardized
            }
        }
        return standardized.resolvingSymlinksInPath().standardized
    }
}
