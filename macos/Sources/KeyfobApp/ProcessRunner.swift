import Foundation
import Combine

public struct LogEntry: Identifiable, Equatable {
    public let id: UUID
    public let timestamp: Date
    public let formattedLine: String
    public let isError: Bool

    public init(timestamp: Date = Date(), formattedLine: String, isError: Bool = false) {
        self.id = UUID()
        self.timestamp = timestamp
        self.formattedLine = formattedLine
        self.isError = isError
    }
}

public class ProcessRunner: ObservableObject {
    public static let shared = ProcessRunner()

    private let logQueue = DispatchQueue(label: "io.github.mlepriberluti.keyfob.log")
    private var _lastLogOutput: String = ""
    private var bufferedLogEntries: [LogEntry] = []

    @Published public private(set) var logEntries: [LogEntry] = []
    @Published public private(set) var logRevision: Int = 0

    public var lastLogOutput: String {
        logQueue.sync { _lastLogOutput }
    }

    public static let processTimeout: TimeInterval = 120
    public static let interactiveTimeout: TimeInterval = 600
    private static let killGrace: TimeInterval = 10
    private static let eofTimeout: DispatchTimeInterval = .seconds(5)

    private static let logHighWater = 40_000
    private static let logKeep = 32_000
    private static let maxEntries = 800

    private init() {}

    private final class RunHandle {
        let process: Process
        let label: String
        let cancelled = AtomicFlag()

        init(process: Process, label: String) {
            self.process = process
            self.label = label
        }
    }

    private let stateQueue = DispatchQueue(label: "io.github.mlepriberluti.keyfob.proc")
    private var _currentOperation: RunHandle?

    @discardableResult
    public func cancelCurrentOperation(reason: String) -> Bool {
        guard let handle = stateQueue.sync(execute: { _currentOperation }) else {
            appendLog("Cancel requested, but no cancellable operation is running.")
            return false
        }
        guard handle.process.isRunning else {
            appendLog("Cancel requested, but the operation had already finished.")
            return false
        }
        handle.cancelled.set()
        appendLog("Cancelling '\(handle.label)': \(reason)")
        Self.terminateTree(handle.process, log: { self.appendLog($0) })
        return true
    }

    private static func terminateTree(_ process: Process, log: @escaping (String) -> Void) {
        guard process.isRunning else { return }
        terminateTree(pid: process.processIdentifier, log: log, isRootAlive: { process.isRunning })
    }

    public static func terminateTree(
        pid root: pid_t,
        log: @escaping (String) -> Void,
        isRootAlive: (() -> Bool)? = nil
    ) {
        let rootAlive = isRootAlive ?? { kill(root, 0) == 0 }
        guard rootAlive() else { return }
        let tree = [root] + descendants(of: root)

        if tree.count > 1 {
            log("Signalling \(tree.count) processes: \(tree.map(String.init).joined(separator: ", ")).")
        }
        for pid in tree.reversed() {
            kill(pid, SIGTERM)
        }

        DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
            for pid in tree.dropFirst().reversed() where kill(pid, 0) == 0 {
                log("PID \(pid) survived SIGTERM; sending SIGKILL.")
                kill(pid, SIGKILL)
            }
            if rootAlive() {
                log("PID \(root) survived SIGTERM; sending SIGKILL.")
                kill(root, SIGKILL)
            }
        }
    }

    private static func descendants(of root: pid_t) -> [pid_t] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [] }

        let stride = MemoryLayout<kinfo_proc>.stride
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 1)
        guard sysctl(&mib, 4, &table, &size, nil, 0) == 0 else { return [] }

        var childrenOf: [pid_t: [pid_t]] = [:]
        for entry in table.prefix(size / stride) {
            childrenOf[entry.kp_eproc.e_ppid, default: []].append(entry.kp_proc.p_pid)
        }

        var seen: Set<pid_t> = [root]
        var found: [pid_t] = []
        var pending = childrenOf[root] ?? []
        while let pid = pending.popLast() {
            guard seen.insert(pid).inserted else { continue }
            found.append(pid)
            pending.append(contentsOf: childrenOf[pid] ?? [])
        }
        return found
    }

    public static func trimLogPreservingLines(_ text: String, highWater: Int, keep: Int) -> String {
        guard text.utf16.count > highWater else { return text }
        let suffix = String(text.suffix(keep))
        if let newlineIdx = suffix.firstIndex(of: "\n") {
            return String(suffix[suffix.index(after: newlineIdx)...])
        }
        return suffix
    }

    public func clearLogs() {
        logQueue.sync {
            _lastLogOutput = ""
            bufferedLogEntries.removeAll()
        }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.logEntries = []
            self.logRevision &+= 1
        }
    }

    public func appendLog(_ text: String, isError: Bool = false) {
        let now = Date()
        let timestamp = DateFormatter.localizedString(from: now, dateStyle: .short, timeStyle: .medium)
        let redacted = LogRedactor.redact(text)
        let lines = redacted.split(separator: "\n", omittingEmptySubsequences: false)
        let formattedEntries: [LogEntry] = lines.map { line in
            LogEntry(timestamp: now, formattedLine: "[\(timestamp)] \(line)", isError: isError)
        }
        let appendedBlock = formattedEntries.map(\.formattedLine).joined(separator: "\n") + "\n"

        let snapshotEntries: [LogEntry] = logQueue.sync {
            _lastLogOutput += appendedBlock
            _lastLogOutput = Self.trimLogPreservingLines(
                _lastLogOutput,
                highWater: Self.logHighWater,
                keep: Self.logKeep
            )
            bufferedLogEntries.append(contentsOf: formattedEntries)
            if bufferedLogEntries.count > Self.maxEntries {
                bufferedLogEntries.removeFirst(bufferedLogEntries.count - Self.maxEntries)
            }
            return bufferedLogEntries
        }

        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.logEntries = snapshotEntries
            self.logRevision &+= 1
        }
    }

    public func runKeyfob(
        args: [String],
        operationLabel: String? = nil,
        timeout: TimeInterval = ProcessRunner.processTimeout,
        cancellable: Bool = false,
        completion: @escaping (Int32, String, String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }

            guard let resolved = ConfigManager.shared.resolveCLI() else {
                let err = "Could not find the `keyfob` CLI. Install it with `pipx install keyfob` or `uv tool install keyfob`, or choose its path in Settings."
                self.appendLog(err, isError: true)
                DispatchQueue.main.async {
                    completion(KeyfobExit.dependencyMissing.rawValue, "", err)
                }
                return
            }

            let process = Process()
            let outPipe = Pipe()
            let errPipe = Pipe()

            process.executableURL = URL(fileURLWithPath: resolved.executablePath)
            var fullArgs = resolved.prefixArgs
            fullArgs.append(contentsOf: args)
            process.arguments = fullArgs

            if let wd = resolved.workingDirectory {
                process.currentDirectoryURL = URL(fileURLWithPath: wd)
            }
            process.standardOutput = outPipe
            process.standardError = errPipe

            var env = ProcessInfo.processInfo.environment
            let home = NSHomeDirectory() as NSString
            let extraPaths = [
                home.appendingPathComponent(".local/bin"),
                home.appendingPathComponent(".local/share/mise/shims"),
                home.appendingPathComponent(".pyenv/shims"),
                home.appendingPathComponent(".asdf/shims"),
                "/opt/homebrew/bin",
                "/usr/local/bin",
                "/usr/bin",
                "/bin",
                "/usr/sbin",
                "/sbin",
            ].joined(separator: ":")
            if let currentPath = env["PATH"] {
                env["PATH"] = "\(currentPath):\(extraPaths)"
            } else {
                env["PATH"] = extraPaths
            }
            if env["PYTHONPYCACHEPREFIX"] == nil || env["PYTHONPYCACHEPREFIX"]?.isEmpty == true {
                env["PYTHONPYCACHEPREFIX"] = (NSHomeDirectory() as NSString)
                    .appendingPathComponent(".cache/keyfob/pycache")
            }
            process.environment = env

            self.appendLog("Running: \(resolved.executablePath) \(fullArgs.joined(separator: " "))")

            do {
                let outHandle = outPipe.fileHandleForReading
                let errHandle = errPipe.fileHandleForReading

                var outData = Data()
                var errData = Data()

                let outQueue = DispatchQueue(label: "io.github.mlepriberluti.keyfob.stdout")
                let errQueue = DispatchQueue(label: "io.github.mlepriberluti.keyfob.stderr")
                let group = DispatchGroup()

                group.enter()
                outHandle.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        outHandle.readabilityHandler = nil
                        group.leave()
                    } else {
                        outQueue.async { outData.append(data) }
                    }
                }

                group.enter()
                errHandle.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty {
                        errHandle.readabilityHandler = nil
                        group.leave()
                    } else {
                        errQueue.async {
                            errData.append(data)
                            if let str = String(data: data, encoding: .utf8), !str.isEmpty {
                                self.appendLog(str.trimmingCharacters(in: .whitespacesAndNewlines))
                            }
                        }
                    }
                }

                try process.run()

                let resolvedLabel = operationLabel
                    ?? args.first(where: { !$0.hasPrefix("-") })
                    ?? args.first
                    ?? "run"
                let handle = RunHandle(process: process, label: resolvedLabel)
                if cancellable {
                    self.stateQueue.sync { self._currentOperation = handle }
                }

                let timeoutFlag = AtomicFlag()
                let timeoutTask = DispatchWorkItem {
                    guard process.isRunning else { return }
                    timeoutFlag.set()
                    self.appendLog("Process exceeded \(Int(timeout))s; terminating.", isError: true)
                    Self.terminateTree(process, log: { self.appendLog($0) })
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutTask)

                process.waitUntilExit()
                timeoutTask.cancel()

                if cancellable {
                    self.stateQueue.sync {
                        if self._currentOperation === handle { self._currentOperation = nil }
                    }
                }

                let eofResult = group.wait(timeout: .now() + Self.eofTimeout)
                if eofResult == .timedOut {
                    self.appendLog("Warning: output pipes did not close; a child process may still be running.", isError: true)
                    outHandle.readabilityHandler = nil
                    errHandle.readabilityHandler = nil
                }

                let output = outQueue.sync { String(data: outData, encoding: .utf8) ?? "" }
                let errorOutput = errQueue.sync { String(data: errData, encoding: .utf8) ?? "" }
                let cancelled = handle.cancelled.isSet
                let timedOut = timeoutFlag.isSet

                let exitCode: Int32
                if cancelled {
                    exitCode = KeyfobExit.interrupted.rawValue
                } else if timedOut {
                    exitCode = KeyfobExit.failure.rawValue
                } else {
                    exitCode = process.terminationStatus
                }

                if cancelled {
                    self.appendLog("Process cancelled at the user's request.")
                } else if timedOut {
                    self.appendLog("Process terminated due to timeout.", isError: true)
                } else {
                    let described = KeyfobExit.from(exitCode)?.describedForLog ?? "unknown code"
                    self.appendLog(
                        "Process completed with exit code \(exitCode) (\(described)).",
                        isError: exitCode != 0
                    )
                }

                DispatchQueue.main.async {
                    completion(exitCode, output, errorOutput)
                }
            } catch {
                let err = "Failed to launch process: \(error.localizedDescription)"
                self.appendLog(err, isError: true)
                DispatchQueue.main.async {
                    completion(KeyfobExit.failure.rawValue, "", err)
                }
            }
        }
    }
}
