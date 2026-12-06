import Darwin
import Foundation

public enum AntigravityClient {
    public static func executable() -> URL? {
        let env = ProcessInfo.processInfo.environment
        if let override = env["ANTIGRAVITY_CLI_PATH"],
            !override.isEmpty,
            FileManager.default.isExecutableFile(atPath: override)
        {
            return URL(fileURLWithPath: override)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "\(home)/.gemini/bin/agy",
            "\(home)/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy",
            "/Applications/Antigravity.app/Contents/Resources/bin/agy",
            "\(home)/Applications/Antigravity.app/Contents/Resources/bin/agy",
            "/Applications/Gemini.app/Contents/Resources/bin/agy",
            "\(home)/Applications/Gemini.app/Contents/Resources/bin/agy",
        ]
        return candidates.first(where: FileManager.default.isExecutableFile(atPath:)).map(
            URL.init(fileURLWithPath:))
    }

    public static func removeTemporaryDirectories() {
        try? FileManager.default.removeItem(
            at: AccountVault.directory.appendingPathComponent("agy-tmp"))
    }

    /// Creates a private directory containing failing `open`/`xdg-open` launchers so a passive
    /// background refresh never pops a browser sign-in tab when `agy` session expires.
    private static func guardDirectory() throws -> URL {
        let root = AccountVault.directory.appendingPathComponent("agy-tmp")
        let manager = FileManager.default
        try manager.createDirectory(
            at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        let dir = root.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(
            at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let blocker = Data("#!/bin/sh\nexit 1\n".utf8)
        for name in ["open", "xdg-open"] {
            let file = dir.appendingPathComponent(name)
            guard
                manager.createFile(
                    atPath: file.path, contents: blocker, attributes: [.posixPermissions: 0o700])
            else {
                throw UsageError.unavailable("Не удалось подготовить проверку Antigravity.")
            }
        }
        return dir
    }

    private static func stop(_ process: Process) {
        if process.isRunning { process.terminate() }
        let end = Date().addingTimeInterval(1)
        while process.isRunning && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }

    /// Runs `agy usage --json` against the user's current local Antigravity profile.
    /// Zero tokens are consumed; auto-update and passive browser sign-in are disabled.
    public static func fetch(timeout: TimeInterval = 30) throws -> UsageSnapshot {
        guard let executable = executable() else {
            throw UsageError.unavailable(
                "Не найден CLI Antigravity (agy). Запустите Antigravity или проверьте ~/.gemini/bin/agy."
            )
        }
        let guardDir = try guardDirectory()
        defer { try? FileManager.default.removeItem(at: guardDir) }

        let process = Process()
        process.executableURL = executable
        process.arguments = ["usage", "--json"]
        var environment = ProcessInfo.processInfo.environment
        // Upstream requires lowercase literal "true"; "1" is ignored.
        environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        let blockedLauncher = guardDir.appendingPathComponent("open").path
        environment["BROWSER"] = blockedLauncher
        let existingPath = environment["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PATH"] = "\(guardDir.path):\(existingPath)"
        process.environment = environment
        process.currentDirectoryURL = guardDir
        process.standardInput = FileHandle.nullDevice

        let output = Pipe()
        let errorOutput = Pipe()
        process.standardOutput = output
        process.standardError = errorOutput

        try Task<Never, Never>.checkCancellation()
        try process.run()
        defer {
            stop(process)
            try? output.fileHandleForReading.close()
            try? errorOutput.fileHandleForReading.close()
        }

        let deadline = Date().addingTimeInterval(timeout)
        let outFD = output.fileHandleForReading.fileDescriptor
        let errFD = errorOutput.fileHandleForReading.fileDescriptor
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var outOpen = true
        var errOpen = true

        while (outOpen || errOpen || process.isRunning) && Date() < deadline {
            if Task<Never, Never>.isCancelled { throw CancellationError() }
            var descriptors: [pollfd] = []
            if outOpen { descriptors.append(pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)) }
            if errOpen { descriptors.append(pollfd(fd: errFD, events: Int16(POLLIN), revents: 0)) }
            if descriptors.isEmpty {
                if !process.isRunning { break }
                Thread.sleep(forTimeInterval: 0.05)
                continue
            }
            let polled = descriptors.withUnsafeMutableBufferPointer { ptr in
                poll(ptr.baseAddress, nfds_t(ptr.count), 200)
            }
            if polled < 0 {
                if errno == EINTR { continue }
                break
            }
            if polled == 0 {
                if !process.isRunning && !outOpen && !errOpen { break }
                continue
            }
            for item in descriptors {
                if item.revents & Int16(POLLIN) != 0 {
                    var bytes = [UInt8](repeating: 0, count: 65536)
                    let count = Darwin.read(item.fd, &bytes, bytes.count)
                    if count <= 0 {
                        if item.fd == outFD { outOpen = false } else { errOpen = false }
                    } else if item.fd == outFD {
                        stdoutBuffer.append(contentsOf: bytes.prefix(count))
                        guard stdoutBuffer.count <= 2_097_152 else {
                            throw UsageError.invalidResponse
                        }
                    } else {
                        if stderrBuffer.count < 65_536 {
                            stderrBuffer.append(contentsOf: bytes.prefix(count))
                        }
                    }
                } else if item.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 {
                    if item.fd == outFD { outOpen = false } else { errOpen = false }
                }
            }
        }

        if process.isRunning {
            throw UsageError.unavailable(
                "Antigravity CLI не ответил вовремя. Повторим автоматически.")
        }
        try Task<Never, Never>.checkCancellation()

        // Extract JSON object even if CLI printed diagnostic lines around it.
        if let jsonSlice = extractJSONObject(from: stdoutBuffer) {
            return try UsageParser.antigravity(jsonSlice)
        }

        let stdoutText = String(data: stdoutBuffer, encoding: .utf8) ?? ""
        let stderrText = String(data: stderrBuffer, encoding: .utf8) ?? ""
        let combined = "\(stderrText)\n\(stdoutText)".lowercased()
        if combined.contains("auth") || combined.contains("login") || combined.contains("sign in")
            || combined.contains("unauthenticated")
        {
            throw UsageError.signIn(
                "Вход в Antigravity истёк. Откройте Antigravity или выполните вход в терминале (agy)."
            )
        }
        throw UsageError.unavailable("Antigravity CLI не вернул данные о лимитах.")
    }

    private static func extractJSONObject(from data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        if (try? JSONSerialization.jsonObject(with: data)) is [String: Any] {
            return data
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        for line in text.split(whereSeparator: \.isNewline).reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.first == "{", trimmed.last == "}",
                let candidate = trimmed.data(using: .utf8),
                (try? JSONSerialization.jsonObject(with: candidate)) is [String: Any]
            else { continue }
            return candidate
        }
        return nil
    }
}
