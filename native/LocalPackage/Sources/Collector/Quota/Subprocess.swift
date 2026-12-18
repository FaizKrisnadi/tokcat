import Darwin
import Foundation

// Port of the subprocess guard in agent_usage.rs (:865-946).
//
// `Command::output()` with a deadline, killing the child if it overruns.
// Both callers run on the refresh loop's schedule and shell out to binaries
// that can block forever: `security` raises a modal when the keychain ACL no
// longer matches the caller, and a wedged `claude` shim never returns.
//
// A spawn failure is a `.failure`. Otherwise the three outcomes stay
// distinct: `.failed` means the binary ran and answered no, `.timedOut`
// means we learned nothing. Callers must not collapse those two — for
// `security`, "no such keychain item" and "the read stalled" lead to
// opposite conclusions about whether Claude is set up at all.
// (Encodes commit a804dd5: the reap shares the read's deadline, and a
// timeout is never folded into "ran and said no".)

/// Ceiling for the helper binaries we shell out to (`security`, `claude`).
let subprocessTimeout: TimeInterval = 5

/// Outcome of `outputWithTimeout`, kept three-way on purpose.
enum SubprocessOutcome: Sendable {
    /// Exited zero; stdout captured.
    case ok(Data)
    /// Ran to completion and exited non-zero.
    case failed
    /// Hit the deadline and was killed. Says nothing about the answer.
    case timedOut
}

/// Coordinates non-blocking pipe draining (`DispatchSourceRead`), process exit
/// (`Process.terminationHandler`), deadline enforcement (`DispatchSourceTimer`),
/// and Swift task cancellation on a single serial `DispatchQueue` so Swift's
/// cooperative thread pool is never blocked by `DispatchSemaphore` or `usleep`.
private final class SubprocessRunState: @unchecked Sendable {
    private let queue: DispatchQueue
    private let process: Process
    private let readHandle: FileHandle
    private let readSource: any DispatchSourceRead
    private let timer: any DispatchSourceTimer

    private var buffer = Data()
    private var stdoutEOF = false
    private var terminated = false
    private var terminationStatus: Int32 = -1
    private var finished = false
    private var readSourceCancelled = false
    private var timerCancelled = false

    private var continuation: CheckedContinuation<Result<SubprocessOutcome, QuotaError>, Never>?
    private var pendingResult: Result<SubprocessOutcome, QuotaError>?

    init(process: Process, readHandle: FileHandle, timeout: TimeInterval) {
        let queue = DispatchQueue(label: "tokcat.subprocess", qos: .utility)
        self.queue = queue
        self.process = process
        self.readHandle = readHandle

        let fd = readHandle.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        self.readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        self.timer = DispatchSource.makeTimerSource(queue: queue)

        readSource.setEventHandler { [weak self] in
            self?.drainStdout()
        }
        readSource.setCancelHandler { [readHandle] in
            try? readHandle.close()
        }

        timer.setEventHandler { [weak self] in
            self?.onTimeoutOrCancel()
        }
        timer.schedule(deadline: .now() + max(timeout, 0))
    }

    func start() throws {
        // Install terminationHandler before launching so a fast-exiting child
        // can never complete before the handler is attached.
        process.terminationHandler = { [weak self] proc in
            let status = proc.terminationStatus
            proc.terminationHandler = nil
            guard let self else { return }
            self.queue.async {
                self.terminated = true
                self.terminationStatus = status
                self.maybeFinish()
            }
        }
        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            cancelSources()
            readSource.resume()
            timer.resume()
            throw error
        }
        readSource.resume()
        timer.resume()
    }

    func attach(
        _ continuation: CheckedContinuation<Result<SubprocessOutcome, QuotaError>, Never>
    ) {
        queue.async {
            if let result = self.pendingResult {
                self.pendingResult = nil
                continuation.resume(returning: result)
            } else {
                self.continuation = continuation
            }
        }
    }

    func cancel() {
        queue.async {
            self.onTimeoutOrCancel()
        }
    }

    private func drainStdout() {
        guard !finished && !stdoutEOF else { return }
        let fd = readHandle.fileDescriptor
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = chunk.withUnsafeMutableBytes { buf in
                Darwin.read(fd, buf.baseAddress, buf.count)
            }
            if n > 0 {
                buffer.append(chunk, count: n)
                continue
            }
            if n == 0 {
                stdoutEOF = true
                cancelReadSource()
                maybeFinish()
                return
            }
            if errno == EINTR { continue }
            if errno == EAGAIN || errno == EWOULDBLOCK { return }
            stdoutEOF = true
            cancelReadSource()
            maybeFinish()
            return
        }
    }

    private func maybeFinish() {
        guard !finished && terminated && stdoutEOF else { return }
        let outcome: SubprocessOutcome = terminationStatus == 0 ? .ok(buffer) : .failed
        finish(with: .success(outcome))
    }

    private func onTimeoutOrCancel() {
        guard !finished else { return }
        if !terminated {
            let pid = process.processIdentifier
            if pid > 0 {
                _ = kill(pid, SIGKILL)
            }
        }
        finish(with: .success(.timedOut))
    }

    private func finish(with result: Result<SubprocessOutcome, QuotaError>) {
        guard !finished else { return }
        finished = true
        cancelSources()
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: result)
        } else {
            pendingResult = result
        }
    }

    private func cancelReadSource() {
        guard !readSourceCancelled else { return }
        readSourceCancelled = true
        readSource.cancel()
    }

    private func cancelSources() {
        cancelReadSource()
        if !timerCancelled {
            timerCancelled = true
            timer.cancel()
        }
    }
}

/// `output_with_timeout`: asynchronously run `executable` with `arguments`,
/// draining stdout with a shared deadline covering both stdout EOF and process
/// exit. `.failure(error)` is a spawn failure only.
func outputWithTimeout(
    _ executable: String,
    _ arguments: [String],
    timeout: TimeInterval
) async -> Result<SubprocessOutcome, QuotaError> {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice

    let state = SubprocessRunState(
        process: process,
        readHandle: stdout.fileHandleForReading,
        timeout: timeout)
    do {
        try state.start()
    } catch {
        return .failure(QuotaError("\(error.localizedDescription)"))
    }

    return await withTaskCancellationHandler {
        await withCheckedContinuation { continuation in
            state.attach(continuation)
        }
    } onCancel: {
        state.cancel()
    }
}

/// SIGKILL then reap. Used by synchronous callers (`GrokProvider` stdio fallback).
func killAndReap(_ process: Process) {
    let pid = process.processIdentifier
    if pid > 0 {
        _ = kill(pid, SIGKILL)
    }
    process.waitUntilExit()
}
