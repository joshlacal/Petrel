#if os(macOS)
    import Foundation
    import Synchronization

    /// Bounded in-memory cache of namespaced generic-password keys confirmed absent
    /// from the macOS legacy file-based keychain (`kSecUseDataProtectionKeychain: false`).
    final class LegacyGenericPasswordAbsenceCache: Sendable {
        private static let maxEntries = 500
        private let keys = Mutex<Set<String>>([])

        func contains(_ namespacedKey: String) -> Bool {
            keys.withLock { $0.contains(namespacedKey) }
        }

        func markAbsent(_ namespacedKey: String) {
            keys.withLock { set in
                if set.count >= Self.maxEntries, !set.contains(namespacedKey) {
                    set.removeAll()
                }
                set.insert(namespacedKey)
            }
        }

        func clear(forNamespace namespace: String) {
            let prefix = "\(namespace)."
            keys.withLock { set in
                set = set.filter { !$0.hasPrefix(prefix) }
            }
        }
    }
#endif
