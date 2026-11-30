import Foundation

/// Runs a local tool. Arguments never pass through a shell.
public enum Subprocess {
    public struct Result: Sendable {
        public let standardOutput: Data
        public let standardError: Data
        public let status: Int32

        public var succeeded: Bool { status == 0 }
    }

    /// Collects pipe output off the calling thread so a large stream cannot deadlock.
    private final class Buffer: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func append(_ data: Data) {
            lock.lock()
            defer { lock.unlock() }
            storage.append(data)
        }

        var value: Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    /// Runs `arguments`, returning its output without inspecting the exit status.
    ///
    /// Use this directly whenever the output may contain key material; the caller
    /// is then responsible for keeping that output out of any error it raises.
    public static func run(
        _ arguments: [String],
        input: Data? = nil,
        extraEnvironment: [String: String] = [:],
        timeout: TimeInterval = 60
    ) throws -> Result {
        guard let executable = arguments.first else {
            throw ResignError("內部錯誤：未指定要執行的工具。")
        }
        let name = URL(fileURLWithPath: executable).lastPathComponent
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(arguments.dropFirst())
        if !extraEnvironment.isEmpty {
            var environment = ProcessInfo.processInfo.environment
            environment.merge(extraEnvironment) { _, new in new }
            process.environment = environment
        }

        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe
        let inputPipe = input.map { _ in Pipe() }
        process.standardInput = inputPipe ?? FileHandle.nullDevice

        let outputBuffer = Buffer()
        let errorBuffer = Buffer()
        let readers = DispatchGroup()
        let queue = DispatchQueue(label: "resignkit.subprocess", attributes: .concurrent)
        for (pipe, buffer) in [(outputPipe, outputBuffer), (errorPipe, errorBuffer)] {
            queue.async(group: readers) {
                buffer.append(pipe.fileHandleForReading.readDataToEndOfFile())
            }
        }

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            throw ResignError("無法執行 \(name)：\(error.localizedDescription)")
        }

        if let inputPipe, let input {
            queue.async {
                let handle = inputPipe.fileHandleForWriting
                // The tool may exit before reading everything; a broken pipe is not fatal.
                try? handle.write(contentsOf: input)
                try? handle.close()
            }
        }

        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 3) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                finished.wait()
            }
            readers.wait()
            throw ResignError("\(name) 執行逾時。")
        }
        readers.wait()
        return Result(standardOutput: outputBuffer.value,
                      standardError: errorBuffer.value,
                      status: process.terminationStatus)
    }

    /// Runs `arguments` and raises when it fails, quoting the tail of its diagnostics.
    ///
    /// Only for tools whose output is safe to surface. Anything that can emit key
    /// material must call ``run(_:input:extraEnvironment:timeout:)`` instead.
    @discardableResult
    public static func runChecked(
        _ arguments: [String],
        input: Data? = nil,
        extraEnvironment: [String: String] = [:],
        timeout: TimeInterval = 60
    ) throws -> Result {
        let result = try run(arguments, input: input, extraEnvironment: extraEnvironment, timeout: timeout)
        guard result.succeeded else {
            let name = URL(fileURLWithPath: arguments[0]).lastPathComponent
            var detail = String(decoding: result.standardError + Data("\n".utf8) + result.standardOutput,
                                as: UTF8.self)
            if detail.count > 14_000 {
                detail = String(detail.suffix(14_000))
            }
            throw ResignError("\(name) 執行失敗：\n\(detail.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return result
    }
}
