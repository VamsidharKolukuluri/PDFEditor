import Foundation

/// CoreText is documented as thread-safe, but font-manager enumeration, table
/// copying and glyph lookups running concurrently on different threads have
/// deadlocked in this process (reproducible in the parallel test suite). All of
/// FontMatch's CoreText work goes through this one recursive lock; the calls are
/// cheap, so serialising them costs nothing noticeable.
enum CoreTextLock {
    private static let lock = NSRecursiveLock()

    static func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
