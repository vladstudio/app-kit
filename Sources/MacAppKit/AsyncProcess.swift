import Foundation
import os

public struct ProcessOutput: Sendable {
    public let status: Int32
    public let stdout: Data
    public let stderr: Data
}

public enum AsyncProcessError: Error, Sendable {
    case timedOut
}

public enum AsyncProcess {
    public static func run(
        executable: URL,
        arguments: [String] = [],
        environment: [String: String]? = nil,
        input: Data? = nil,
        captureStdout: Bool = true,
        captureStderr: Bool = true,
        maxOutputBytes: Int = 10_000_000,
        timeout: Duration? = nil,
        killGracePeriod: Duration = .seconds(2)
    ) async throws -> ProcessOutput {
        try Task.checkCancellation()

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        if let environment { process.environment = environment }

        let stdinPipe = input != nil ? Pipe() : nil
        let stdoutPipe = captureStdout ? Pipe() : nil
        let stderrPipe = captureStderr ? Pipe() : nil
        process.standardInput = stdinPipe ?? FileHandle.nullDevice
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        process.standardError = stderrPipe ?? FileHandle.nullDevice

        let box = ProcessBox(process)
        let state = OSAllocatedUnfairLock(initialState: State())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global().async {
                    if state.withLock({ $0.cancelled }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: error)
                        return
                    }

                    let alreadyCancelled = state.withLock { s in
                        s.started = true
                        return s.cancelled
                    }
                    if alreadyCancelled {
                        box.terminate(grace: killGracePeriod)
                    }

                    var timeoutItem: DispatchWorkItem?
                    if let timeout {
                        let item = DispatchWorkItem {
                            let shouldTerminate = state.withLock { s -> Bool in
                                guard !s.finished else { return false }
                                s.timedOut = true
                                return s.started
                            }
                            if shouldTerminate {
                                box.terminate(grace: killGracePeriod)
                            }
                        }
                        timeoutItem = item
                        DispatchQueue.global().asyncAfter(
                            deadline: .now() + timeout.seconds,
                            execute: item
                        )
                    }

                    nonisolated(unsafe) var outData = Data()
                    nonisolated(unsafe) var errData = Data()
                    let group = DispatchGroup()

                    if let input, let stdinPipe {
                        group.enter()
                        DispatchQueue.global().async {
                            let fd = stdinPipe.fileHandleForWriting.fileDescriptor
                            _ = fcntl(fd, F_SETNOSIGPIPE, 1)
                            try? stdinPipe.fileHandleForWriting.write(contentsOf: input)
                            try? stdinPipe.fileHandleForWriting.close()
                            group.leave()
                        }
                    }

                    if let stdoutPipe {
                        group.enter()
                        DispatchQueue.global().async {
                            outData = readPipe(stdoutPipe.fileHandleForReading, maxBytes: maxOutputBytes)
                            group.leave()
                        }
                    }

                    if let stderrPipe {
                        group.enter()
                        DispatchQueue.global().async {
                            errData = readPipe(stderrPipe.fileHandleForReading, maxBytes: maxOutputBytes)
                            group.leave()
                        }
                    }

                    group.wait()
                    process.waitUntilExit()
                    timeoutItem?.cancel()

                    let (wasCancelled, wasTimedOut) = state.withLock { s in
                        s.finished = true
                        return (s.cancelled, s.timedOut)
                    }

                    if wasCancelled {
                        continuation.resume(throwing: CancellationError())
                    } else if wasTimedOut {
                        continuation.resume(throwing: AsyncProcessError.timedOut)
                    } else {
                        continuation.resume(returning: ProcessOutput(
                            status: process.terminationStatus,
                            stdout: outData,
                            stderr: errData
                        ))
                    }
                }
            }
        } onCancel: {
            let shouldTerminate = state.withLock { s -> Bool in
                s.cancelled = true
                return s.started && !s.finished
            }
            if shouldTerminate {
                box.terminate(grace: killGracePeriod)
            }
        }
    }

    private struct State {
        var started = false
        var finished = false
        var cancelled = false
        var timedOut = false
    }

    private final class ProcessBox: @unchecked Sendable {
        weak var process: Process?

        init(_ process: Process) {
            self.process = process
        }

        func terminate(grace: Duration) {
            guard let process else { return }
            process.terminate()
            DispatchQueue.global().asyncAfter(deadline: .now() + grace.seconds) { [weak process] in
                guard let process, process.isRunning else { return }
                kill(process.processIdentifier, SIGKILL)
            }
        }
    }

    private static func readPipe(_ fh: FileHandle, maxBytes: Int) -> Data {
        var data = Data()
        while data.count < maxBytes {
            let chunk = fh.readData(ofLength: min(65536, maxBytes - data.count))
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        // Drain remaining output so the child never blocks on a full pipe buffer.
        while !fh.readData(ofLength: 65536).isEmpty {}
        return data
    }
}

private extension Duration {
    var seconds: Double {
        let (sec, atto) = components
        return Double(sec) + Double(atto) / 1e18
    }
}
