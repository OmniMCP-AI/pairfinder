import Foundation

public struct PreviewPaneFocus {
    public enum Pane: String, Hashable, Codable { case left, right }
    public private(set) var active: Pane = .left
    public init() {}
    public mutating func record(_ pane: Pane?) { if let pane { active = pane } }
}

public final class PreviewWorker {
    public typealias Loader = (Data) throws -> PreviewDetails
    private struct Request {
        let generation: Int
        let path: Data
        let completion: (Result<PreviewDetails, Error>) -> Void
    }
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "PairFinder.preview.metadata", qos: .userInitiated)
    private let loader: Loader
    private var generation = 0
    private var pending: Request?
    private var running = false

    public init(loader: @escaping Loader = PreviewDetails.inspect(rawPath:)) { self.loader = loader }

    public func submit(rawPath: Data, completion: @escaping (Result<PreviewDetails, Error>) -> Void) {
        lock.lock()
        generation += 1
        pending = Request(generation: generation, path: rawPath, completion: completion)
        let start = !running
        running = true
        lock.unlock()
        if start { queue.async { self.drain() } }
    }

    public func cancel() {
        lock.lock()
        generation += 1
        pending = nil
        lock.unlock()
    }

    private func drain() {
        while true {
            lock.lock()
            guard let request = pending else {
                running = false
                lock.unlock()
                return
            }
            pending = nil
            lock.unlock()
            let result = Result { try loader(request.path) }
            DispatchQueue.main.async {
                self.lock.lock()
                let current = self.generation == request.generation
                self.lock.unlock()
                if current { request.completion(result) }
            }
        }
    }
}
