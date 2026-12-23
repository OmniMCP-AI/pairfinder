import Darwin
import Foundation

// Temporary diagnostic shared by the app and the exact-folder probe.
enum NativeStartupTrace {
    static let environmentKey = "PAIRFINDER_NATIVE_STARTUP_TRACE"
    static let path = ProcessInfo.processInfo.environment[environmentKey]
    private static let descriptor = path?.withCString {
        Darwin.open($0, O_WRONLY | O_APPEND | O_CLOEXEC)
    } ?? -1

    static var enabled: Bool { descriptor >= 0 }

    static func mark(_ event: @autoclosure () -> String) {
        guard enabled else { return }
        let timestamp = DispatchTime.now().uptimeNanoseconds
        let line = "\(timestamp) \(getpid()) \(event())\n"
        let count = line.utf8.count
        // Each process appends one complete record with one system call.
        line.withCString { bytes in
            _ = Darwin.write(descriptor, bytes, count)
        }
    }
}
