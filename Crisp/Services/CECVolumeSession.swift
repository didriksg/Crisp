import Foundation
import os

/// Serializes remote key presses for one connection. A replacement session on the same
/// controller must wait for the previous session's last key release.
@MainActor
final class CECVolumeSession {
    private static let log = Logger(subsystem: "com.crisp.app", category: "volume")
    private static var queues: [String: DispatchSerialQueue] = [:]
    private let link: Link
    private var keys = CECKeyQueue()
    private var task: Task<Void, Never>?
    private var ready = false
    /// The TV's answer after a run of presses, nil when it did not answer. Mute is a toggle key, so the
    /// state can only be asked for.
    var onStatus: ((CECVolume.Status?) -> Void)?
    /// ponytail: a guess, not measured on a TV. Raise it if a TV reports the old mute state.
    private static let statusDelay = Duration.milliseconds(300)

    init(controller: String) {
        let queue = Self.queues[controller] ?? DispatchSerialQueue(label: "com.crisp.app.cec.\(controller)")
        Self.queues[controller] = queue
        link = Link(controller: controller, queue: queue)
    }

    /// Once per connection. With `ask`, one frame goes out and only the TV's acknowledge makes the session
    /// ready (false: sent, not acknowledged). Without, only the tunnel and the address are read.
    func start(ask: Bool, _ completion: @escaping (Result<Bool, CECVolume.Failure>) -> Void) {
        guard task == nil else { return }
        task = Task { [weak self, link] in
            let result: Result<Bool, CECVolume.Failure>
            do {
                result = .success(try await link.ready(ask: ask))
            } catch let failure as CECVolume.Failure {
                result = .failure(failure)
            } catch is CancellationError {
                return
            } catch {
                result = .failure(.unavailable)
            }
            guard let self, !Task.isCancelled else { return }
            self.ready = result == .success(true)
            completion(result)
        }
    }

    func press(_ key: CECVolume.Key) {
        guard ready, keys.enqueue(key) else { return }
        // The queue was empty, so the earlier task is past its presses: this stops only its status read.
        task?.cancel()
        task = Task { [weak self, link] in
            while !Task.isCancelled, let key = self?.keys.active {
                let success = (try? await link.press(key)) != nil
                if !success && !Task.isCancelled { Self.log.notice("CEC volume transmission failed") }
                self?.keys.finished(success: success)
            }
            try? await Task.sleep(for: Self.statusDelay)
            guard !Task.isCancelled else { return }
            let status = try? await link.read()
            guard !Task.isCancelled else { return }
            self?.onStatus?(status)
        }
    }

    func invalidate() {
        ready = false
        task?.cancel()
        keys = CECKeyQueue()
    }

    /// Blocking AUX calls run on a dedicated serial queue. Cache only the
    /// endpoint, rechecking the system's tunnel and address on every request.
    private actor Link {
        let controller: String
        let queue: DispatchSerialQueue
        nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
        #if arch(arm64)
        private var endpoint: CECAux?
        #endif

        init(controller: String, queue: DispatchSerialQueue) {
            self.controller = controller
            self.queue = queue
        }

        private func wire() throws -> CECVolume {
            try Task.checkCancellation()
            #if arch(arm64)
            let device = try endpoint ?? CECAux(controller: controller)
            endpoint = device
            return try CECVolume(device)
            #else
            throw CECVolume.Failure.unavailable
            #endif
        }

        func ready(ask: Bool) throws -> Bool {
            let wire = try wire()
            return try !ask || wire.isTV()
        }

        func read() throws -> CECVolume.Status {
            try wire().status()
        }

        func press(_ key: CECVolume.Key) throws {
            try wire().press(key)
        }
    }
}
