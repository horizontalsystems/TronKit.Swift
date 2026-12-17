import Combine
import Foundation
import HsExtensions
import HsToolKit

protocol ISyncTimerDelegate: AnyObject {
    func didUpdate(state: SyncTimer.State)
    func sync()
}

class SyncTimer {
    weak var delegate: ISyncTimerDelegate?

    // Never read, but kept alive here: its publisher does not retain it
    private let reachabilityManager: ReachabilityManager
    private let syncInterval: TimeInterval
    private var cancellables = Set<AnyCancellable>()

    // Guards the state and the fields below
    private let lock: NSLock
    private let statePublished: LockedPublished<State>
    private var isReachable: Bool? // the last known value
    private var isStarted = false
    private var isRunning = false // started and reachable
    private var timer: Timer?
    private var tickTask: AnyTask?

    init(reachabilityManager: ReachabilityManager, syncInterval: TimeInterval) {
        self.reachabilityManager = reachabilityManager
        self.syncInterval = syncInterval

        let lock = NSLock()
        self.lock = lock
        statePublished = LockedPublished(.notReady(error: Kit.SyncError.notStarted), lock: lock)

        statePublished.publisher
            .sink { [weak self] state in
                self?.delegate?.didUpdate(state: state)
            }
            .store(in: &cancellables)

        reachabilityManager.$isReachable
            .sink { [weak self] reachable in
                self?.handleUpdate(reachable: reachable)
            }
            .store(in: &cancellables)

        // Read after subscribing, so that no change is missed; a value already received is newer
        let reachable = reachabilityManager.isReachable
        lock.lock()
        isReachable = isReachable ?? reachable
        lock.unlock()
    }

    deinit {
        // Must not capture `self`, not even weakly: forming a weak reference during deinit traps
        DispatchQueue.main.async { [timer] in
            timer?.invalidate()
        }
    }

    private func onFireTimer() {
        let task = Task(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled else {
                return
            }

            self?.delegate?.sync()
        }.erased()

        lock.lock()
        let previousTask = tickTask
        tickTask = isStarted ? task : nil
        lock.unlock()

        previousTask?.cancel()
    }

    /// On the main queue only. Follows the current state, so the order of the queued calls does not matter.
    private func updateTimer() {
        let newTimer = Timer(timeInterval: syncInterval, repeats: true) { [weak self] _ in
            self?.onFireTimer()
        }
        newTimer.tolerance = 0.5

        lock.lock()
        let previousTimer = timer
        let isRunning = isRunning
        timer = isRunning ? newTimer : nil
        lock.unlock()

        previousTimer?.invalidate()

        if isRunning {
            RunLoop.main.add(newTimer, forMode: .default)
        }
    }

    private func scheduleTimerUpdate() {
        DispatchQueue.main.async { [weak self] in
            self?.updateTimer()
        }
    }

    private func end(state: State?) {
        lock.lock()
        isStarted = false
        isRunning = false
        let task = tickTask
        tickTask = nil
        if let state {
            statePublished.stage(state)
        }
        lock.unlock()

        task?.cancel()
        statePublished.publishStaged()
        scheduleTimerUpdate()
    }

    private func handleUpdate(reachable: Bool) {
        lock.lock()
        isReachable = reachable

        guard isStarted else {
            lock.unlock()
            return
        }

        stageReachability()
        lock.unlock()

        statePublished.publishStaged()
        scheduleTimerUpdate()
    }

    /// The caller holds the lock, and calls `publishStaged` and `scheduleTimerUpdate` after releasing it
    private func stageReachability() {
        let reachable = isReachable ?? false
        isRunning = reachable
        statePublished.stage(reachable ? .ready : .notReady(error: Kit.SyncError.noNetworkConnection))
    }
}

extension SyncTimer {
    var state: State {
        statePublished.value
    }

    func start() {
        lock.lock()
        isStarted = true
        stageReachability()
        lock.unlock()

        statePublished.publishStaged()
        scheduleTimerUpdate()
    }

    func stop() {
        end(state: .notReady(error: Kit.SyncError.notStarted))
    }

    /// Stops without publishing a state
    func cancel() {
        end(state: nil)
    }
}

extension SyncTimer {
    enum State: Equatable {
        case ready
        case notReady(error: Error)

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.ready, .ready): return true
            case let (.notReady(lhsError), .notReady(rhsError)): return "\(lhsError)" == "\(rhsError)"
            default: return false
            }
        }
    }
}
