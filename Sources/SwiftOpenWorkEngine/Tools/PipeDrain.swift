import Foundation

/// Collects what a child process writes, and knows when it has all of it.
///
/// A process exiting does not mean its output has been read: the reading thread may still hold the
/// last chunk. So wait for end-of-file on every pipe, then close it. A program the child left running
/// can hold a pipe open for ever, hence the grace period.
final class PipeDrain: @unchecked Sendable {
    private let lock = NSLock()
    private var open: [FileHandle] = []
    private var whenDone: (@Sendable () -> Void)?

    func read(_ handle: FileHandle, into append: @escaping @Sendable (Data) -> Void) {
        lock.withLock { open.append(handle) }
        handle.readabilityHandler = { [self] handle in
            // Held across the read and the append, so finishing cannot slip in between them.
            lock.lock()
            guard open.contains(where: { $0 === handle }) else { lock.unlock(); return }
            let data = handle.availableData
            if data.isEmpty {
                close(handle)
            } else {
                append(data)
            }
            let done = open.isEmpty ? claim() : nil
            lock.unlock()
            done?()
        }
    }

    /// Call `done` once, as soon as every pipe has ended or after `grace` seconds.
    func finish(grace: TimeInterval = 1, _ done: @escaping @Sendable () -> Void) {
        lock.lock()
        whenDone = done
        let now = open.isEmpty ? claim() : nil
        lock.unlock()
        if let now { now(); return }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + grace) { [self] in
            lock.lock()
            let late = claim()
            if late != nil { open.forEach { close($0) } }
            lock.unlock()
            late?()
        }
    }

    /// Both require `lock`.
    private func claim() -> (@Sendable () -> Void)? {
        defer { whenDone = nil }
        return whenDone
    }

    private func close(_ handle: FileHandle) {
        handle.readabilityHandler = nil
        try? handle.close()
        open.removeAll { $0 === handle }
    }
}
