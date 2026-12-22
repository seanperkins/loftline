#if canImport(Dispatch)
import Dispatch
#endif

/// Sends a raw pointer across threads for disjoint-slice parallel writes.
struct SendableMutablePointer<T>: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<T>
    @inline(__always) init(_ pointer: UnsafeMutablePointer<T>) { self.pointer = pointer }
    @inline(__always) subscript(index: Int) -> T {
        get { pointer[index] }
        nonmutating set { pointer[index] = newValue }
    }
}

/// Sends a read-only raw pointer across threads for parallel reads.
struct SendablePointer<T>: @unchecked Sendable {
    let pointer: UnsafePointer<T>
    @inline(__always) init(_ pointer: UnsafePointer<T>) { self.pointer = pointer }
    @inline(__always) subscript(index: Int) -> T { pointer[index] }
}

/// Cross-platform parallel loop. Falls back to serial execution for small counts or platforms
/// without libdispatch.
@inline(__always)
func parallelFor(_ count: Int, minParallelCount: Int = 2, _ body: @Sendable (Int) -> Void) {
    guard count > 0 else { return }
    #if canImport(Dispatch)
    if count >= minParallelCount {
        DispatchQueue.concurrentPerform(iterations: count, execute: body)
        return
    }
    #endif
    for i in 0..<count { body(i) }
}
