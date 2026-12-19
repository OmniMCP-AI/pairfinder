import Foundation
import Darwin

public final class ListingWorker {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "pairfinder.listing", qos: .userInitiated)
    private var pending: (Int, String, String, () -> Void, (Result<Data, Error>) -> Void)?
    private var generation = 0
    private var active: Process?
    private var running = false

    public init() {}

    @discardableResult
    public func submit(executable: String, path: String, onStart: @escaping () -> Void = {}, completion: @escaping (Result<Data, Error>) -> Void) -> Bool {
        lock.lock()
        generation += 1
        pending = (generation, executable, path, onStart, completion)
        let pid = active?.processIdentifier
        let waiting = running
        if !running {
            running = true
            queue.async { self.run() }
        }
        if let pid { kill(pid, SIGKILL) }
        lock.unlock()
        return waiting
    }

    public func cancel() {
        lock.lock()
        generation += 1
        pending = nil
        if let pid = active?.processIdentifier { kill(pid, SIGKILL) }
        lock.unlock()
    }

    private func run() {
        while true {
            lock.lock()
            guard let request = pending else {
                running = false
                lock.unlock()
                return
            }
            pending = nil
            let process = Process()
            process.executableURL = URL(fileURLWithPath: request.1)
            process.arguments = [request.2]
            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            lock.unlock()
            do {
                try process.run()
                lock.lock()
                active = process
                let started = generation == request.0
                if !started { kill(process.processIdentifier, SIGKILL) }
                lock.unlock()
                if started { DispatchQueue.main.async { request.3() } }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                let errorData = errors.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                let result: Result<Data, Error>
                if process.terminationStatus == 0 {
                    result = .success(data)
                } else {
                    let message = String(data: errorData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    result = .failure(NSError(domain: "PairFinder", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: message?.isEmpty == false ? message! : "Unable to read this location."]))
                }
                lock.lock()
                active = nil
                let current = generation == request.0
                lock.unlock()
                if current { DispatchQueue.main.async { request.4(result) } }
            } catch {
                lock.lock()
                let current = generation == request.0
                lock.unlock()
                if current { DispatchQueue.main.async { request.4(.failure(error)) } }
            }
        }
    }
}
