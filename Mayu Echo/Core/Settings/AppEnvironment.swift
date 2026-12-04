import Foundation

/// Keeps unit tests, which run inside the app, away from the user's real data.
nonisolated enum AppEnvironment {
    static let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    /// Where settings and API connections are saved. Tests run inside the app, so they use
    /// their own place. Otherwise, they could change the user's real settings.
    ///
    /// `UserDefaults` is thread-safe but isn't marked Sendable.
    nonisolated(unsafe) static let defaults: UserDefaults = isRunningTests
        ? UserDefaults(suiteName: "com.piggylabs.Mayu-Echo.tests") ?? .standard
        : .standard
}
