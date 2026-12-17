import Combine
import Foundation

/// A value behind a lock that publishes distinct changes, outside the lock and in the order they were made
final class LockedPublished<Value: Equatable> {
    private let lock: NSLock
    private let subject = PassthroughSubject<Value, Never>()
    private var current: Value
    private var staged = [Value]()
    private var isPublishing = false

    /// An owner that changes the value together with its own state passes its lock here and uses `stage`
    init(_ value: Value, lock: NSLock = NSLock()) {
        current = value
        self.lock = lock
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Does not send the initial value
    var publisher: AnyPublisher<Value, Never> {
        subject.eraseToAnyPublisher()
    }

    func set(_ value: Value) {
        lock.lock()
        stage(value)
        lock.unlock()

        publishStaged()
    }

    /// Changes the value. The caller holds the lock, and calls `publishStaged` after releasing it.
    func stage(_ value: Value) {
        guard value != current else {
            return
        }

        current = value
        staged.append(value)
    }

    /// When another thread is already publishing, it also sends these values, so the order is kept
    func publishStaged() {
        lock.lock()

        guard !isPublishing else {
            lock.unlock()
            return
        }

        isPublishing = true

        while !staged.isEmpty {
            let value = staged.removeFirst()
            lock.unlock()
            subject.send(value)
            lock.lock()
        }

        isPublishing = false
        lock.unlock()
    }
}
