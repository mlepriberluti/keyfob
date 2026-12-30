import Foundation

/// A process holding `~/.aws/.keyfob.lock`.
public struct LockHolder {
    public let pid: pid_t
    public let command: String
    public let ownedByUs: Bool

    public var displayName: String {
        let shortened = command
            .split(separator: " ")
            .map { $0.hasPrefix("/") ? (String($0) as NSString).lastPathComponent : String($0) }
            .joined(separator: " ")

        let limit = 52
        return shortened.count > limit ? String(shortened.prefix(limit - 1)) + "…" : shortened
    }
}

public enum LockInspector {
    public static var lockPath: String {
        let override = ProcessInfo.processInfo.environment["KEYFOB_AWS_DIR"]
            .flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
        let dir = override ?? (NSHomeDirectory() as NSString).appendingPathComponent(".aws")
        return (dir as NSString).appendingPathComponent(".keyfob.lock")
    }

    public static func holders(of path: String = LockInspector.lockPath) -> [LockHolder] {
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        guard let fields = run("/usr/sbin/lsof", ["-F", "pcu", "--", path]) else { return [] }

        var pids: [pid_t] = []
        var shortNames: [pid_t: String] = [:]
        var ownedByUs: [pid_t: Bool] = [:]
        let me = getuid()
        let selfPid = pid_t(ProcessInfo.processInfo.processIdentifier)
        var current: pid_t?

        for line in fields.split(separator: "\n") {
            let value = String(line.dropFirst())
            switch line.first {
            case "p":
                current = pid_t(value)
                if let pid = current, pid != selfPid { pids.append(pid) }
            case "c":
                if let pid = current { shortNames[pid] = value }
            case "u":
                if let pid = current { ownedByUs[pid] = (uid_t(value) == me) }
            default:
                break
            }
        }

        let commands = commandLines(for: pids)
        return pids.map { pid in
            LockHolder(
                pid: pid,
                command: LogRedactor.redact(commands[pid] ?? shortNames[pid] ?? "unknown"),
                ownedByUs: ownedByUs[pid] ?? false
            )
        }
    }

    private static func commandLines(for pids: [pid_t]) -> [pid_t: String] {
        guard !pids.isEmpty else { return [:] }
        let list = pids.map(String.init).joined(separator: ",")
        guard let out = run("/bin/ps", ["-o", "pid=,command=", "-p", list]) else { return [:] }

        var result: [pid_t: String] = [:]
        for line in out.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard let split = trimmed.firstIndex(of: " "),
                  let pid = pid_t(trimmed[trimmed.startIndex..<split]) else { continue }
            result[pid] = String(trimmed[split...]).trimmingCharacters(in: .whitespaces)
        }
        return result
    }

    private static func run(_ tool: String, _ args: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice

        do { try process.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }
}
