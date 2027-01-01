import Foundation

final class EventCounter {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return storedValue
    }

    func increment() {
        lock.lock()
        storedValue += 1
        lock.unlock()
    }

    func reset() {
        lock.lock()
        storedValue = 0
        lock.unlock()
    }
}

