import Foundation
import Combine

public enum MenuBarDisplayStyle: String, CaseIterable, Identifiable {
    case iconOnly = "icon_only"
    case compactTimer = "compact_timer"
    case fullTimer = "full_timer"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .iconOnly: return "Icon only"
        case .compactTimer: return "Icon + compact timer (e.g. 2h)"
        case .fullTimer: return "Icon + full timer (e.g. 2h 15m)"
        }
    }
}

/// How Keyfob.app invokes the `keyfob` CLI.
public struct ResolvedCLI: Equatable {
    public let executablePath: String
    public let prefixArgs: [String]
    public let workingDirectory: String?

    public var displayPath: String {
        prefixArgs.isEmpty
            ? executablePath
            : "\(executablePath) \(prefixArgs.joined(separator: " "))"
    }
}

public class ConfigManager: ObservableObject {
    public static let shared = ConfigManager()

    public static let cliPathKey = "keyfob_cli_path"
    public static let launchAgentLabel = "io.github.mlepriberluti.keyfob"

    public static var launchAgentPlistPath: String {
        (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    @Published public private(set) var launchAtLogin: Bool
    @Published public var autoRenewEnabled: Bool {
        didSet { UserDefaults.standard.set(autoRenewEnabled, forKey: "keyfob_auto_renew_enabled") }
    }
    @Published public var autoRenewThresholdMinutes: Int {
        didSet { UserDefaults.standard.set(autoRenewThresholdMinutes, forKey: "keyfob_auto_renew_threshold") }
    }
    @Published public var warningThresholdMinutes: Int {
        didSet { UserDefaults.standard.set(warningThresholdMinutes, forKey: "keyfob_warning_threshold") }
    }
    @Published public var notifyOnSSOExpiry: Bool {
        didSet { UserDefaults.standard.set(notifyOnSSOExpiry, forKey: "keyfob_notify_sso") }
    }
    @Published public var notifyOnSuccess: Bool {
        didSet { UserDefaults.standard.set(notifyOnSuccess, forKey: "keyfob_notify_success") }
    }
    @Published public var quickRenewProfileName: String {
        didSet { UserDefaults.standard.set(quickRenewProfileName, forKey: "keyfob_quick_profile") }
    }
    @Published public var menuBarDisplayStyle: MenuBarDisplayStyle {
        didSet { UserDefaults.standard.set(menuBarDisplayStyle.rawValue, forKey: "keyfob_menubar_style") }
    }
    @Published public private(set) var customCLIPath: String
    private var cachedLoginShellCLI: String?? = nil

    private init() {
        let defaults = UserDefaults.standard
        self.launchAtLogin = FileManager.default.fileExists(atPath: Self.launchAgentPlistPath)
        self.autoRenewEnabled = defaults.object(forKey: "keyfob_auto_renew_enabled") != nil
            ? defaults.bool(forKey: "keyfob_auto_renew_enabled")
            : false
        let rawThreshold = defaults.integer(forKey: "keyfob_auto_renew_threshold")
        self.autoRenewThresholdMinutes = rawThreshold > 0 ? rawThreshold : 15
        let rawWarning = defaults.integer(forKey: "keyfob_warning_threshold")
        self.warningThresholdMinutes = rawWarning > 0 ? rawWarning : 30
        self.notifyOnSSOExpiry = defaults.object(forKey: "keyfob_notify_sso") != nil
            ? defaults.bool(forKey: "keyfob_notify_sso")
            : true
        self.notifyOnSuccess = defaults.object(forKey: "keyfob_notify_success") != nil
            ? defaults.bool(forKey: "keyfob_notify_success")
            : true
        self.quickRenewProfileName = defaults.string(forKey: "keyfob_quick_profile") ?? ""
        if let rawStyle = defaults.string(forKey: "keyfob_menubar_style"),
           let parsedStyle = MenuBarDisplayStyle(rawValue: rawStyle) {
            self.menuBarDisplayStyle = parsedStyle
        } else {
            self.menuBarDisplayStyle = .compactTimer
        }
        self.customCLIPath = defaults.string(forKey: Self.cliPathKey) ?? ""
    }

    /// Resolve the default accounts.yaml path (mirroring `keyfob.paths.default_config_file`).
    public var configFilePath: String {
        let env = ProcessInfo.processInfo.environment
        if let overrideCfg = env["KEYFOB_CONFIG"], !overrideCfg.isEmpty {
            return (overrideCfg as NSString).expandingTildeInPath
        }
        let baseDir: String
        if let xdg = env["XDG_CONFIG_HOME"], !xdg.isEmpty {
            baseDir = ((xdg as NSString).expandingTildeInPath as NSString).appendingPathComponent("keyfob")
        } else {
            baseDir = (NSHomeDirectory() as NSString).appendingPathComponent(".config/keyfob")
        }
        return (baseDir as NSString).appendingPathComponent("accounts.yaml")
    }

    public var configFileExists: Bool {
        FileManager.default.fileExists(atPath: configFilePath)
    }

    public static func abbreviateHomePath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    public var displayConfigFilePath: String {
        Self.abbreviateHomePath(configFilePath)
    }

    /// Mirror of `keyfob.paths.log_dir() / "keyfob.log"`.
    public var cliLogFilePath: String {
        let env = ProcessInfo.processInfo.environment
        if let overrideLogDir = env["KEYFOB_LOG_DIR"], !overrideLogDir.isEmpty {
            let expanded = (overrideLogDir as NSString).expandingTildeInPath
            return (expanded as NSString).appendingPathComponent("keyfob.log")
        }
        let stateDir: String
        if let overrideHome = env["KEYFOB_HOME"], !overrideHome.isEmpty {
            stateDir = (overrideHome as NSString).expandingTildeInPath
        } else {
            stateDir = (NSHomeDirectory() as NSString).appendingPathComponent(".keyfob")
        }
        return ((stateDir as NSString).appendingPathComponent("logs") as NSString)
            .appendingPathComponent("keyfob.log")
    }

    public var appVersionString: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "dev"
        let build = info["CFBundleVersion"] as? String
        if let build = build, !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short
    }

    /// Effective Quick Renew profile: explicit choice if present, otherwise first enabled profile.
    public func effectiveQuickRenewProfile(from profiles: [ProfileInfo]) -> String? {
        if !quickRenewProfileName.isEmpty,
           profiles.contains(where: { $0.name == quickRenewProfileName }) {
            return quickRenewProfileName
        }
        return profiles.first(where: { $0.enabled })?.name ?? profiles.first?.name
    }

    public func reloadExternalState() {
        cachedLoginShellCLI = nil
        let update = {
            self.launchAtLogin = FileManager.default.fileExists(atPath: Self.launchAgentPlistPath)
            self.customCLIPath = UserDefaults.standard.string(forKey: Self.cliPathKey) ?? ""
        }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
    }

    public func setCustomCLIPath(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.cliPathKey)
            let update = { self.customCLIPath = "" }
            if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
            return true
        }
        guard FileManager.default.isExecutableFile(atPath: trimmed) else { return false }
        UserDefaults.standard.set(trimmed, forKey: Self.cliPathKey)
        let update = { self.customCLIPath = trimmed }
        if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }
        return true
    }

    /// Locate an executable `keyfob` CLI:
    /// 1. Explicit Settings override
    /// 2. Standard install & shim paths (`~/.local/bin`, Homebrew, mise, pyenv, asdf, pip --user, PATH)
    /// 3. One-shot login shell lookup (`command -v keyfob`) for custom shell PATH setups
    /// 4. Local development repo checkout inferred from `Keyfob.app`
    public func resolveCLI() -> ResolvedCLI? {
        let fm = FileManager.default
        let home = NSHomeDirectory()

        if !customCLIPath.isEmpty, fm.isExecutableFile(atPath: customCLIPath) {
            return ResolvedCLI(executablePath: customCLIPath, prefixArgs: [], workingDirectory: nil)
        }

        // Standard standalone installs & version-manager shims.
        var candidates: [String] = [
            (home as NSString).appendingPathComponent(".local/bin/keyfob"),
            "/opt/homebrew/bin/keyfob",
            "/usr/local/bin/keyfob",
            (home as NSString).appendingPathComponent(".venvs/keyfob/bin/keyfob"),
            (home as NSString).appendingPathComponent(".local/share/mise/shims/keyfob"),
            (home as NSString).appendingPathComponent(".pyenv/shims/keyfob"),
            (home as NSString).appendingPathComponent(".asdf/shims/keyfob"),
        ]

        // macOS `pip install --user` places scripts under ~/Library/Python/3.X/bin.
        let userPythonDir = (home as NSString).appendingPathComponent("Library/Python")
        if let versions = try? fm.contentsOfDirectory(atPath: userPythonDir) {
            for version in versions.sorted(by: >) {
                let candidate = ((userPythonDir as NSString).appendingPathComponent(version) as NSString)
                    .appendingPathComponent("bin/keyfob")
                candidates.append(candidate)
            }
        }

        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = (String(dir) as NSString).appendingPathComponent("keyfob")
                if !candidates.contains(candidate) {
                    candidates.append(candidate)
                }
            }
        }

        for candidate in candidates where fm.isExecutableFile(atPath: candidate) {
            return ResolvedCLI(executablePath: candidate, prefixArgs: [], workingDirectory: nil)
        }

        // Local dev checkout: <repo>/macos/Keyfob.app -> <repo>
        let inferredRepo = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .path
        if fm.fileExists(atPath: (inferredRepo as NSString).appendingPathComponent("keyfob/__init__.py")) {
            let repoCli = (inferredRepo as NSString).appendingPathComponent(".venv/bin/keyfob")
            if fm.isExecutableFile(atPath: repoCli) {
                return ResolvedCLI(executablePath: repoCli, prefixArgs: [], workingDirectory: inferredRepo)
            }
            let repoPy = (inferredRepo as NSString).appendingPathComponent(".venv/bin/python")
            if fm.isExecutableFile(atPath: repoPy) {
                return ResolvedCLI(
                    executablePath: repoPy,
                    prefixArgs: ["-m", "keyfob"],
                    workingDirectory: inferredRepo
                )
            }
        }

        // Fallback: ask the user's login shell once for custom PATH managers (conda, nix, etc.).
        if let shellFound = resolveCLIViaLoginShell(), fm.isExecutableFile(atPath: shellFound) {
            return ResolvedCLI(executablePath: shellFound, prefixArgs: [], workingDirectory: nil)
        }

        return nil
    }

    private func resolveCLIViaLoginShell() -> String? {
        if let cached = cachedLoginShellCLI {
            return cached
        }
        let shells = [
            ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh",
            "/bin/zsh",
            "/bin/bash",
        ]
        var seen: Set<String> = []
        for shell in shells where seen.insert(shell).inserted && FileManager.default.isExecutableFile(atPath: shell) {
            let p = Process()
            let outPipe = Pipe()
            p.executableURL = URL(fileURLWithPath: shell)
            p.arguments = ["-lc", "command -v keyfob"]
            p.standardOutput = outPipe
            p.standardError = FileHandle.nullDevice

            do {
                try p.run()
                let deadline = DispatchTime.now() + .seconds(3)
                let done = DispatchSemaphore(value: 0)
                p.terminationHandler = { _ in done.signal() }
                if done.wait(timeout: deadline) == .timedOut {
                    p.terminate()
                    continue
                }
                guard p.terminationStatus == 0 else { continue }
                let data = outPipe.fileHandleForReading.readDataToEndOfFile()
                if let raw = String(data: data, encoding: .utf8)?
                    .split(separator: "\n")
                    .last
                    .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }),
                   !raw.isEmpty,
                   raw.hasPrefix("/") {
                    cachedLoginShellCLI = .some(raw)
                    return raw
                }
            } catch {
                continue
            }
        }
        cachedLoginShellCLI = .some(nil)
        return nil
    }

    public var needsCLIPath: Bool { resolveCLI() == nil }

    private func resolveLaunchAgentScript() -> String? {
        let bundleSibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent("install_launch_agent.sh")
            .path
        if FileManager.default.fileExists(atPath: bundleSibling) {
            return bundleSibling
        }
        return nil
    }

    /// Install or remove the LaunchAgent plist directly (works even when copied
    /// to /Applications without the helper shell script beside it).
    @discardableResult
    public func setLaunchAtLogin(_ enabled: Bool) -> (success: Bool, error: String?) {
        if let scriptPath = resolveLaunchAgentScript() {
            return runLaunchAgentScript(scriptPath, enabled: enabled)
        }
        return manageLaunchAgentInline(enabled: enabled)
    }

    private func runLaunchAgentScript(_ scriptPath: String, enabled: Bool) -> (Bool, String?) {
        let task = Process()
        let outPipe = Pipe()
        let errPipe = Pipe()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = enabled ? [scriptPath] : [scriptPath, "--uninstall"]
        task.standardOutput = outPipe
        task.standardError = errPipe

        do {
            try task.run()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()

            let actualInstalled = FileManager.default.fileExists(atPath: Self.launchAgentPlistPath)
            let update = { self.launchAtLogin = actualInstalled }
            if Thread.isMainThread { update() } else { DispatchQueue.main.async(execute: update) }

            if task.terminationStatus == 0 {
                return (true, nil)
            }
            let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let outText = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = !errText.isEmpty ? errText : (!outText.isEmpty ? outText : "Exited with code \(task.terminationStatus).")
            ProcessRunner.shared.appendLog("[LaunchAtLogin] Failed: \(detail)", isError: true)
            return (false, detail)
        } catch {
            reloadExternalState()
            return (false, error.localizedDescription)
        }
    }

    private func manageLaunchAgentInline(enabled: Bool) -> (Bool, String?) {
        let fm = FileManager.default
        let plistPath = Self.launchAgentPlistPath
        let uid = getuid()

        if !enabled {
            _ = runQuick("/bin/launchctl", ["bootout", "gui/\(uid)/\(Self.launchAgentLabel)"])
            try? fm.removeItem(atPath: plistPath)
            reloadExternalState()
            return (true, nil)
        }

        let appPath = Bundle.main.bundleURL.path
        let launchAgentsDir = (plistPath as NSString).deletingLastPathComponent
        let logDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/Keyfob")

        do {
            try fm.createDirectory(atPath: launchAgentsDir, withIntermediateDirectories: true)
            try fm.createDirectory(atPath: logDir, withIntermediateDirectories: true)

            let plist: [String: Any] = [
                "Label": Self.launchAgentLabel,
                "ProgramArguments": ["/usr/bin/open", "-a", appPath],
                "RunAtLoad": true,
                "KeepAlive": false,
                "LimitLoadToSessionType": "Aqua",
                "ProcessType": "Interactive",
                "StandardOutPath": (logDir as NSString).appendingPathComponent("launchagent.out.log"),
                "StandardErrorPath": (logDir as NSString).appendingPathComponent("launchagent.err.log"),
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: plistPath), options: .atomic)

            _ = runQuick("/bin/launchctl", ["bootout", "gui/\(uid)/\(Self.launchAgentLabel)"])
            let status = runQuick("/bin/launchctl", ["bootstrap", "gui/\(uid)", plistPath])
            reloadExternalState()
            if status != 0 {
                return (false, "launchctl bootstrap exited with code \(status).")
            }
            return (true, nil)
        } catch {
            reloadExternalState()
            return (false, error.localizedDescription)
        }
    }

    private func runQuick(_ executable: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            return p.terminationStatus
        } catch {
            return 1
        }
    }
}
