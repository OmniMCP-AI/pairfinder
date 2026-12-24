import Foundation
import Darwin

public final class ListingWorker {
    private typealias PrepareData = (Data) -> (() -> Void)?
    private typealias Request = (Int, String, [Data], () -> Void, prepareData: PrepareData?, (Result<Data, Error>) -> Void,
                                 Pipe?, inheritEnvironment: Bool, beforeLaunch: (() throws -> Void)?)
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "pairfinder.listing", qos: .userInitiated)
    private var pending: Request?
    private var generation = 0
    private var active: pid_t?
    private var running = false

    public init() {}

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    @discardableResult
    public func submit(executable: String, path: String, onStart: @escaping () -> Void = {}, onData: ((Data) -> Void)? = nil, completion: @escaping (Result<Data, Error>) -> Void) -> Bool {
        submit(executable: executable, rawPath: Data(path.utf8), onStart: onStart, onData: onData, completion: completion)
    }

    @discardableResult
    public func submit(executable: String, rawPath: Data, onStart: @escaping () -> Void = {}, onData: ((Data) -> Void)? = nil, completion: @escaping (Result<Data, Error>) -> Void) -> Bool {
        submit(executable: executable, arguments: [rawPath], onStart: onStart, onData: onData, completion: completion)
    }

    @discardableResult
    public func submit(executable: String, arguments: [Data], input: Pipe? = nil, inheritEnvironment: Bool = true,
                       beforeLaunch: (() throws -> Void)? = nil, onStart: @escaping () -> Void = {},
                       onData: ((Data) -> Void)? = nil,
                       completion: @escaping (Result<Data, Error>) -> Void) -> Bool {
        let prepareData: PrepareData? = onData.map { callback in
            { chunk in { callback(chunk) } }
        }
        return enqueue(executable: executable, arguments: arguments, input: input, inheritEnvironment: inheritEnvironment,
                       beforeLaunch: beforeLaunch, onStart: onStart, prepareData: prepareData, completion: completion)
    }

    @discardableResult
    public func submitListing(executable: String, rawPath: Data, beforeLaunch: (() throws -> Void)? = nil,
                              onStart: @escaping () -> Void = {},
                              onRows: @escaping ([ListingRow]) -> Void,
                              completion: @escaping (Result<Void, Error>) -> Void) -> Bool {
        var decoder = ListingDecoder()
        return enqueue(executable: executable, arguments: [rawPath], input: nil, inheritEnvironment: true,
                       beforeLaunch: beforeLaunch, onStart: onStart,
                       prepareData: { chunk in
            let rows = decoder.consume(chunk)
            guard !rows.isEmpty else { return nil }
            return { onRows(rows) }
        }, completion: { result in
            completion(result.flatMap { _ in
                guard decoder.isComplete else {
                    return .failure(NSError(domain: "PairFinder", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "invalid output."]))
                }
                return .success(())
            })
        })
    }

    private func enqueue(executable: String, arguments: [Data], input: Pipe?, inheritEnvironment: Bool,
                         beforeLaunch: (() throws -> Void)? = nil,
                         onStart: @escaping () -> Void, prepareData: PrepareData?,
                         completion: @escaping (Result<Data, Error>) -> Void) -> Bool {
        lock.lock()
        generation += 1
        pending = (generation, executable, arguments, onStart, prepareData, completion, input, inheritEnvironment, beforeLaunch)
        let waiting = running
        if !running {
            running = true
            queue.async { self.run() }
        }
        if let active { kill(active, SIGKILL) }
        lock.unlock()
        return waiting
    }

    public func cancel() {
        _ = cancelAndReportPending()
    }

    /// Returns whether the latest request was still queued when cancellation took effect.
    public func cancelAndReportPending() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let wasPending = pending != nil
        generation += 1
        pending = nil
        if let active { kill(active, SIGKILL) }
        return wasPending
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
            lock.unlock()
            let result: Result<Data, Error>
            do { result = .success(try execute(request)) }
            catch { result = .failure(error) }
            if isCurrent(request.0) { deliver(request.0) { request.5(result) } }
        }
    }

    private func execute(_ request: Request) throws -> Data {
        guard !request.2.contains(where: { $0.contains(0) }) else { throw posixError(EINVAL) }
        try request.beforeLaunch?()
        var out: [Int32] = [0, 0]
        var err: [Int32] = [0, 0]
        guard pipe(&out) == 0 else { throw posixError(errno) }
        guard pipe(&err) == 0 else {
            let code = errno
            close(out[0]); close(out[1])
            throw posixError(code)
        }
        for fd in [out[0], out[1], err[0], err[1]] {
            if fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 {
                let code = errno
                close(out[0]); close(out[1]); close(err[0]); close(err[1])
                throw posixError(code)
            }
        }
        defer { close(out[0]); close(err[0]) }
        var actions: posix_spawn_file_actions_t?
        var code = posix_spawn_file_actions_init(&actions)
        let actionsInitialized = code == 0
        if code == 0, let input = request.6 {
            let read = input.fileHandleForReading.fileDescriptor
            if fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == -1 {
                code = errno
            } else {
                code = posix_spawn_file_actions_adddup2(&actions, read, STDIN_FILENO)
            }
            if code == 0 && read != STDIN_FILENO {
                code = posix_spawn_file_actions_addclose(&actions, read)
            }
        }
        if code == 0 { code = posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO) }
        if code == 0 { code = posix_spawn_file_actions_adddup2(&actions, err[1], STDERR_FILENO) }
        for fd in [out[0], out[1], err[0], err[1]] where code == 0 {
            code = posix_spawn_file_actions_addclose(&actions, fd)
        }
        let executable = strdup(request.1)!
        let arguments = request.2.map { bytes in
            let pointer = UnsafeMutablePointer<CChar>.allocate(capacity: bytes.count + 1)
            for (index, byte) in bytes.enumerated() { pointer[index] = CChar(bitPattern: byte) }
            pointer[bytes.count] = 0
            return pointer
        }
        let environment = request.inheritEnvironment
            ? ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)")! }
            : []
        defer { free(executable); arguments.forEach { $0.deallocate() }; environment.forEach { free($0) } }
        var argv: [UnsafeMutablePointer<CChar>?] = [executable] + arguments.map(Optional.some) + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = environment.map { $0 } + [nil]
        var pid: pid_t = 0
        var attributes: posix_spawnattr_t?
        let attributeCode = posix_spawnattr_init(&attributes)
        if code == 0 { code = attributeCode }
        if code == 0 { code = posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)) }
        if code == 0 { code = posix_spawn(&pid, executable, &actions, &attributes, &argv, &envp) }
        if attributeCode == 0 { posix_spawnattr_destroy(&attributes) }
        if actionsInitialized { posix_spawn_file_actions_destroy(&actions) }
        if let input = request.6 { try? input.fileHandleForReading.close() }
        close(out[1]); close(err[1])
        guard code == 0 else { throw posixError(code) }

        lock.lock()
        active = pid
        let started = generation == request.0
        if !started { kill(pid, SIGKILL) }
        lock.unlock()
        if started { deliver(request.0, request.3) }

        var descriptors = [pollfd(fd: out[0], events: Int16(POLLIN), revents: 0), pollfd(fd: err[0], events: Int16(POLLIN), revents: 0)]
        var buffers = [Data(), Data()]
        var status: Int32 = 0
        var exited = false
        var waitError: Int32 = 0
        var ioError: Int32 = 0
        var postExitDeadline: TimeInterval = 0
        var postExitBytes = 0
        var excessOutput = false
        while !exited || descriptors.contains(where: { $0.fd >= 0 }) {
            if !exited {
                lock.lock()
                let waited = waitpid(pid, &status, WNOHANG)
                if waited == pid || (waited < 0 && errno != EINTR) {
                    if waited < 0 { waitError = errno }
                    active = nil
                    exited = true
                    postExitDeadline = ProcessInfo.processInfo.systemUptime + 0.25
                }
                lock.unlock()
            }
            if exited && !descriptors.contains(where: { $0.fd >= 0 }) { break }
            if exited && ProcessInfo.processInfo.systemUptime >= postExitDeadline {
                excessOutput = true
                break
            }
            if !exited && !descriptors.contains(where: { $0.fd >= 0 }) {
                // Both pipes reached EOF. Wait for exit without reaping so cancellation
                // can still signal the child until the locked waitpid clears active.
                var child = siginfo_t()
                if waitid(P_PID, id_t(pid), &child, WEXITED | WNOWAIT) == 0 || errno == EINTR { continue }
            }
            let ready = poll(&descriptors, nfds_t(descriptors.count), exited ? 0 : 100)
            if ready > 0 {
                for index in descriptors.indices where descriptors[index].fd >= 0 && descriptors[index].revents != 0 {
                    var bytes = [UInt8](repeating: 0, count: 16_384)
                    let count = read(descriptors[index].fd, &bytes, bytes.count)
                    if count > 0 {
                        let chunk = Data(bytes.prefix(count))
                        if index == 0, let prepareData = request.prepareData {
                            let deliveryStarted = ProcessInfo.processInfo.systemUptime
                            if isCurrent(request.0), let callback = prepareData(chunk) {
                                deliver(request.0, callback)
                            }
                            if exited {
                                // Allow time to decode and deliver the bytes already read.
                                postExitDeadline += ProcessInfo.processInfo.systemUptime - deliveryStarted
                            }
                        } else if index == 0 || buffers[index].count < 65_536 {
                            buffers[index].append(chunk)
                        }
                        if exited { postExitBytes += count }
                    }
                    else if count == 0 || errno != EINTR { descriptors[index].fd = -1 }
                }
                if exited && (postExitBytes > 4_194_304 || ProcessInfo.processInfo.systemUptime >= postExitDeadline) {
                    excessOutput = true
                    break
                }
            } else if ready == 0 && exited {
                break
            } else if ready < 0 && errno != EINTR {
                ioError = errno
                lock.lock()
                if let active { kill(active, SIGKILL) }
                lock.unlock()
                for index in descriptors.indices { descriptors[index].fd = -1 }
            }
        }
        if waitError != 0 { throw posixError(waitError) }
        if ioError != 0 { throw posixError(ioError) }
        if excessOutput {
            throw NSError(domain: "PairFinder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Listing output continued after the listing process exited."])
        }
        guard status == 0 else {
            let message = String(data: buffers[1], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw NSError(domain: "PairFinder", code: Int(status), userInfo: [NSLocalizedDescriptionKey: message?.isEmpty == false ? message! : "Unable to read this location."])
        }
        return buffers[0]
    }

    private func posixError(_ code: Int32) -> Error {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }

    private func isCurrent(_ id: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == id
    }

    private func deliver(_ id: Int, _ callback: @escaping () -> Void) {
        DispatchQueue.main.sync {
            if self.isCurrent(id) { callback() }
        }
    }
}
