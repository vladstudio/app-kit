import Foundation
import Testing
@testable import MacAppKit

struct AsyncProcessTests {
    @Test func capturesStdoutStderrAndStatus() async throws {
        let out = try await AsyncProcess.run(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "echo hello; echo oops >&2; exit 3"]
        )
        #expect(out.status == 3)
        #expect(String(data: out.stdout, encoding: .utf8) == "hello\n")
        #expect(String(data: out.stderr, encoding: .utf8) == "oops\n")
    }

    @Test func handlesLargeStdinWithoutDeadlock() async throws {
        let payload = Data(repeating: 0x41, count: 256 * 1024)
        let out = try await AsyncProcess.run(
            executable: URL(fileURLWithPath: "/bin/cat"),
            input: payload,
            timeout: .seconds(5)
        )
        #expect(out.status == 0)
        #expect(out.stdout == payload)
    }

    @Test func handlesEarlyExitWithLargeStdinWithoutSigpipe() async throws {
        let payload = Data(repeating: 0x41, count: 256 * 1024)
        let out = try await AsyncProcess.run(
            executable: URL(fileURLWithPath: "/usr/bin/true"),
            input: payload,
            timeout: .seconds(5)
        )
        #expect(out.status == 0)
    }

    @Test func taskCancellationTerminatesProcess() async throws {
        let task = Task {
            try await AsyncProcess.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"]
            )
        }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    @Test func timeoutTerminatesProcess() async throws {
        await #expect(throws: AsyncProcessError.timedOut) {
            try await AsyncProcess.run(
                executable: URL(fileURLWithPath: "/bin/sleep"),
                arguments: ["30"],
                timeout: .milliseconds(100)
            )
        }
    }
}
