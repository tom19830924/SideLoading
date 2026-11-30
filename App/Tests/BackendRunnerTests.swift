import Foundation
import Testing
@testable import SideLoading

/// The worker now only reaches the phone; re-signing is covered by ResignKit's
/// own tests, which do not involve this process bridge at all.
@MainActor
@Suite(.serialized)
struct BackendRunnerTests {
    @Test func bundledEnvironmentIsIndependentOfXcode() async throws {
        let previous = ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        setenv("DEVELOPER_DIR", "/nonexistent", 1)
        defer {
            if let previous { setenv("DEVELOPER_DIR", previous, 1) }
            else { unsetenv("DEVELOPER_DIR") }
        }
        let status = try await BackendRunner().run(EnvironmentStatus.self, arguments: ["environment"])
        #expect(status.runtimeReady)
    }

    @Test func reportsStructuredErrorsAndCanRunAgain() async throws {
        let runner = BackendRunner()
        let arguments = ["install-signed", "--ipa", "/tmp/nonexistent-sideload-test.ipa",
                         "--device", "NOT-A-REAL-DEVICE", "--bundle-id", "test.fixture"]
        for _ in 0..<2 {
            do {
                _ = try await runner.run(DeviceInstallResult.self, arguments: arguments)
                Issue.record("Expected a missing-device error")
            } catch let error as InstallerError {
                // The worker must surface its own message, not a raw exit status.
                #expect(error.message.contains("找不到所選手機"))
            }
        }
    }
}
