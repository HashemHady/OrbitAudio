import Foundation

/// Locates files in `OrbitAudioTests/Fixtures` from the test sources, so tests work from Xcode and `xcodebuild`.
enum Fixtures {
    static func path(_ name: String) -> String {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Support
            .deletingLastPathComponent()   // OrbitAudioTests
            .appendingPathComponent("Fixtures")
            .appendingPathComponent(name)
            .path
    }
}

/// Optional flags for the checks, read from `ORBIT_TEST_ARGS` (for example `--ffmpeg` or `--full`).
/// Each check runs in its own process, so `CommandLine.arguments` belongs to the test runner, not to the check.
enum HarnessArguments {
    static var current: [String] {
        let extra = ProcessInfo.processInfo.environment["ORBIT_TEST_ARGS"] ?? ""
        return ["OrbitAudioTests"] + extra.split(separator: " ").map(String.init)
    }
}
