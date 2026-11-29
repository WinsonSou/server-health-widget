import Foundation

struct DeadlineError: Error, LocalizedError {
    let command: String
    var errorDescription: String? { "timed out after its deadline: \(command)" }
}

struct ShellError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum Shell {
    /// Runs a child process with a hard deadline. Every external command in this app goes
    /// through here: a hung child must never hang a probe.
    @discardableResult
    static func run(_ path: String, _ args: [String], deadline: TimeInterval) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice

        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe

        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }

        do {
            try process.run()
        } catch {
            throw ShellError(message: "cannot run \(path): \(error.localizedDescription)")
        }

        var output = Data()
        let drained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            output = pipe.fileHandleForReading.readDataToEndOfFile()
            drained.signal()
        }

        let command = ([path] + args).joined(separator: " ")
        if exited.wait(timeout: .now() + deadline) == .timedOut {
            process.terminate()
            if exited.wait(timeout: .now() + 1) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + 1)
            }
            throw DeadlineError(command: command)
        }

        _ = drained.wait(timeout: .now() + 2)
        return String(decoding: output, as: UTF8.self)
    }
}
