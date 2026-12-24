import Darwin
import Foundation
import PaneNavigation

/// Keep one query process and its in-memory index for the current Folder Text grant.
final class FolderTextSession {
    private let worker = ListingWorker()
    private var input: Pipe?
    private var output = Data()
    private var pending: ((Result<Data, Error>) -> Void)?

    deinit { worker.cancel() }

    func send(_ request: Data, executable: String, root: Data, scope: String,
              completion: @escaping (Result<Data, Error>) -> Void) {
        precondition(pending == nil)
        pending = completion
        do {
            if input == nil {
                let pipe = Pipe()
                guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                input = pipe
                worker.submit(executable: executable, arguments: [Data("session".utf8), root, Data(scope.utf8)],
                              input: pipe, inheritEnvironment: false, onData: { [weak self] chunk in
                    self?.receive(chunk)
                }) { [weak self] result in
                    switch result {
                    case .success:
                        self?.fail(NSError(domain: "PairFinder", code: 1, userInfo: [
                            NSLocalizedDescriptionKey: "The folder text session ended. Ask again."
                        ]))
                    case .failure(let error):
                        self?.fail(error)
                    }
                }
            }
            var line = request
            line.append(10)
            try input?.fileHandleForWriting.write(contentsOf: line)
        } catch {
            fail(error)
        }
    }

    func cancel() {
        worker.cancel()
        input = nil
        output.removeAll()
        pending = nil
    }

    private func receive(_ chunk: Data) {
        output.append(chunk)
        guard let newline = output.firstIndex(of: 10), let pending else { return }
        let reply = Data(output.prefix(upTo: newline))
        output.removeAll()
        self.pending = nil
        pending(.success(reply))
    }

    private func fail(_ error: Error) {
        let completion = pending
        cancel()
        completion?(.failure(error))
    }
}
