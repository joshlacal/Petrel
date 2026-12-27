import Foundation

/// Writes a generated Swift file tree and prunes stale generated `.swift` files
/// (and empty subdirectories) from the destination directory.
public enum ProjectionWriter {
    public struct Result: Sendable {
        public let written: Int
        public let pruned: Int
    }

    /// Writes `files` (relative paths -> content) under `outputDirectory`, pruning any
    /// pre-existing `.swift` files carrying `SwiftSource.header` that are not in `files`,
    /// then removing any empty directories left behind.
    @discardableResult
    public static func write(
        files: [(path: String, content: String)],
        to outputDirectory: String
    ) throws -> Result {
        let fm = FileManager.default
        let rootURL = URL(fileURLWithPath: outputDirectory, isDirectory: true).standardizedFileURL
        try fm.createDirectory(at: rootURL, withIntermediateDirectories: true)

        let expectedPaths = Set(files.map { normalizeRelativePath($0.path) })
        let headerBytes = Data(SwiftSource.header.utf8)

        // 1. Prune stale generated Swift files before writing new ones.
        var pruned = 0
        let existingFiles = try collectRegularFiles(under: rootURL)
        for (relativePath, fileURL) in existingFiles {
            guard relativePath.hasSuffix(".swift"), !expectedPaths.contains(relativePath) else {
                continue
            }
            if let existingData = fm.contents(atPath: fileURL.path),
               existingData.starts(with: headerBytes) {
                try fm.removeItem(at: fileURL)
                pruned += 1
            }
        }

        // 2. Write all expected files atomically (skipping unchanged files to preserve mtimes).
        for (relativePath, content) in files {
            let normalized = normalizeRelativePath(relativePath)
            let targetURL = rootURL.appendingPathComponent(normalized, isDirectory: false)
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let newData = Data(content.utf8)
            if fm.contents(atPath: targetURL.path) != newData {
                try newData.write(to: targetURL, options: .atomic)
            }
        }

        // 3. Remove empty directories left behind after pruning.
        try removeEmptySubdirectories(under: rootURL)

        return Result(written: files.count, pruned: pruned)
    }

    private static func normalizeRelativePath(_ path: String) -> String {
        path.split(separator: "/").filter { !$0.isEmpty }.joined(separator: "/")
    }

    private static func collectRegularFiles(under rootURL: URL) throws -> [(relativePath: String, url: URL)] {
        let fm = FileManager.default
        var results: [(String, URL)] = []

        func walk(_ directory: URL, prefix: String) throws {
            let entries = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
                options: []
            )
            for entry in entries {
                let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true { continue }
                let rel = prefix.isEmpty ? entry.lastPathComponent : "\(prefix)/\(entry.lastPathComponent)"
                if values.isDirectory == true {
                    try walk(entry, prefix: rel)
                } else if values.isRegularFile == true {
                    results.append((rel, entry))
                }
            }
        }

        try walk(rootURL, prefix: "")
        return results
    }

    private static func removeEmptySubdirectories(under rootURL: URL) throws {
        let fm = FileManager.default

        func prune(_ directory: URL) throws -> Bool {
            let entries = try fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: []
            )
            var isEmpty = true
            for entry in entries {
                let values = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if values.isSymbolicLink == true {
                    isEmpty = false
                } else if values.isDirectory == true {
                    if try prune(entry) {
                        try fm.removeItem(at: entry)
                    } else {
                        isEmpty = false
                    }
                } else {
                    isEmpty = false
                }
            }
            return isEmpty
        }

        _ = try prune(rootURL)
    }
}
