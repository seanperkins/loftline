import CADCore
import Foundation

/// Bounded LRU cache of evaluated per-component `ReliefGrid`s (post-modifiers) for interactive preview.
///
/// Fail-closed invariants:
/// - Entries carrying any `ReliefDiagnostic` are NEVER stored.
/// - `strictForCAM == true` callers NEVER read preview cache entries.
/// - Hard byte ceiling (default 128 MB) evicts least-recently-used entries deterministically.
public final class ReliefEvaluationCache: @unchecked Sendable {
    public struct Key: Hashable, Sendable {
        public var componentID: UUID
        public var component: ReliefComponent
        public var referencedShapes: [Shape]
        public var referencedLayers: [Layer]
        public var gridSpec: ReliefGridSpec
        public var units: LengthUnit

        public init(component: ReliefComponent, document: Document, gridSpec: ReliefGridSpec) {
            self.componentID = component.id
            self.component = component
            let ids = component.source.referencedShapeIDs
            let shapes = ids.compactMap { document.shape(id: $0) }
            self.referencedShapes = shapes
            let layerIDs = Set(shapes.map(\.layerID))
            self.referencedLayers = document.layers.filter { layerIDs.contains($0.id) }
            self.gridSpec = gridSpec
            self.units = document.units
        }
    }

    private struct Entry {
        var grid: ReliefGrid
        var bytes: Int
        var stamp: UInt64
    }

    public static let defaultMaxBytes = 128 * 1024 * 1024

    private let lock = NSLock()
    private let maxBytes: Int
    private var entries: [Key: Entry] = [:]
    private var totalBytes = 0
    private var clock: UInt64 = 0

    public init(maxBytes: Int = ReliefEvaluationCache.defaultMaxBytes) {
        self.maxBytes = max(1, maxBytes)
    }

    public var currentBytes: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalBytes
    }

    public var entryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        totalBytes = 0
    }

    public func lookup(_ key: Key) -> ReliefGrid? {
        lock.lock()
        defer { lock.unlock() }
        guard var e = entries[key] else { return nil }
        clock &+= 1
        e.stamp = clock
        entries[key] = e
        return e.grid
    }

    public func insert(_ grid: ReliefGrid, for key: Key) {
        let bytes = grid.estimatedBytes
        guard bytes <= maxBytes else { return }
        lock.lock()
        defer { lock.unlock() }
        if let existing = entries.removeValue(forKey: key) {
            totalBytes -= existing.bytes
        }
        while totalBytes + bytes > maxBytes, !entries.isEmpty {
            if let victim = entries.min(by: { $0.value.stamp < $1.value.stamp })?.key,
               let removed = entries.removeValue(forKey: victim) {
                totalBytes -= removed.bytes
            } else {
                break
            }
        }
        clock &+= 1
        entries[key] = Entry(grid: grid, bytes: bytes, stamp: clock)
        totalBytes += bytes
    }
}
