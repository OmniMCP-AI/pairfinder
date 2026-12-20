import Foundation

public struct PreviewPaneFocus {
    public enum Pane: String, Hashable, Codable { case left, right }
    public private(set) var active: Pane = .left
    public init() {}
    public mutating func record(_ pane: Pane?) { if let pane { active = pane } }
}

public final class PreviewWorker {
    /// May be called concurrently for up to two selections.
    public typealias Loader = (Data) throws -> PreviewDetails
    private struct Request {
        let generation: Int
        let path: Data
    }
    private struct Timeout: LocalizedError {
        var errorDescription: String? { "The file didn’t respond in time." }
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "PairFinder.preview", qos: .userInitiated, attributes: .concurrent)
    private let loader: Loader
    private let timeout: TimeInterval
    private var generation = 0
    private var pending: Request?
    private var completion: ((Result<PreviewDetails, Error>) -> Void)?
    private var latestDetails: PreviewDetails?
    private var activeWorkers = 0

    public convenience init(loader: @escaping Loader = PreviewDetails.inspect(rawPath:)) {
        self.init(timeout: 4, loader: loader)
    }

    init(timeout: TimeInterval, loader: @escaping Loader) {
        self.timeout = timeout
        self.loader = loader
    }

    public func submit(rawPath: Data, completion: @escaping (Result<PreviewDetails, Error>) -> Void) {
        lock.lock()
        generation += 1
        let id = generation
        pending = Request(generation: id, path: rawPath)
        self.completion = completion
        latestDetails = nil
        // One blocked filesystem lookup leaves a slot for the current selection.
        let startWorker = activeWorkers < 2
        if startWorker { activeWorkers += 1 }
        lock.unlock()
        // A network syscall may outlast the selection. End the UI request independently of the worker.
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in self?.finish(id, result: nil) }
        if startWorker { queue.async { self.drain() } }
    }

    public func cancel() {
        lock.lock()
        clearRequest()
        lock.unlock()
    }

    private func clearRequest() {
        generation += 1
        pending = nil
        completion = nil
        latestDetails = nil
    }

    private func finish(_ id: Int, result: Result<PreviewDetails, Error>?) {
        lock.lock()
        guard generation == id, let completion else { lock.unlock(); return }
        let metadata = latestDetails
        clearRequest()
        lock.unlock()

        if let result {
            completion(result)
        } else if var details = metadata {
            details.content = .unavailable("The mounted share didn’t respond in time.")
            completion(.success(details))
        } else {
            completion(.failure(Timeout()))
        }
    }

    private func drain() {
        while true {
            lock.lock()
            guard let request = pending else {
                activeWorkers -= 1
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            guard isCurrent(request.generation) else { continue }
            let result = Result {
                var details = try loader(request.path)
                lock.lock()
                if generation == request.generation { latestDetails = details }
                lock.unlock()
                details.prepareShareContent { self.isCurrent(request.generation) }
                return details
            }
            DispatchQueue.main.async {
                self.finish(request.generation, result: result)
            }
        }
    }

    private func isCurrent(_ request: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == request
    }
}
