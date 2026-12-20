import Foundation

public enum AdapterLocator {
    public static func executable(_ name: String, override variable: String? = nil) -> String {
        if let variable, let configured = ProcessInfo.processInfo.environment[variable] {
            return configured
        }
        return locate(name, in: .main, checkout: FileManager.default.currentDirectoryPath)
    }

    static func locate(_ name: String, in bundle: Bundle, checkout: String) -> String {
        if bundle.bundleURL.pathExtension == "app", let resources = bundle.resourceURL {
            return resources.appendingPathComponent("Helpers", isDirectory: true)
                .appendingPathComponent(name).path
        }
        return URL(fileURLWithPath: checkout, isDirectory: true)
            .appendingPathComponent("target/debug", isDirectory: true)
            .appendingPathComponent(name).path
    }
}
