import Foundation

/// Reads Codex limits straight from the ChatGPT backend with the stored `auth.json` tokens.
/// No Codex.app and no `codex` binary are needed. Same endpoint the Codex CLI uses internally.
enum CodexHTTPClient {
    static let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    static let tokenURL = URL(string: "https://auth.openai.com/oauth/token")!
    static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"

    struct Tokens {
        var accessToken: String
        var refreshToken: String?
        var accountID: String?
    }

    static func tokens(from auth: Data) -> Tokens? {
        guard let root = try? JSONSerialization.jsonObject(with: auth) as? [String: Any],
            let tokens = root["tokens"] as? [String: Any],
            let access = tokens["access_token"] as? String, !access.isEmpty
        else { return nil }
        var accountID = tokens["account_id"] as? String
        if accountID == nil, let idToken = tokens["id_token"] as? String {
            let auth = claims(idToken)?["https://api.openai.com/auth"] as? [String: Any]
            accountID = auth?["chatgpt_account_id"] as? String
        }
        return Tokens(
            accessToken: access, refreshToken: tokens["refresh_token"] as? String,
            accountID: accountID)
    }

    static func claims(_ jwt: String) -> [String: Any]? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let data = Data(base64Encoded: payload) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// True when the access token expires within a minute (or its expiry is unreadable: let the server decide).
    static func isExpiring(_ accessToken: String, now: Date = Date()) -> Bool {
        guard let exp = claims(accessToken)?["exp"] as? NSNumber else { return false }
        return Date(timeIntervalSince1970: exp.doubleValue) < now.addingTimeInterval(60)
    }

    static func fetch(
        auth: Data, timeout: TimeInterval, authChanged: (Data) -> Void
    ) throws -> CodexClient.Reading {
        guard var tokens = tokens(from: auth) else {
            throw UsageError.signIn("Войдите в этот аккаунт Codex заново.")
        }
        var current = auth
        func refreshTokens() throws {
            current = try refresh(auth: current, timeout: timeout)
            authChanged(current)
            guard let updated = Self.tokens(from: current) else {
                throw UsageError.signIn("Вход в этот аккаунт Codex истёк. Войдите заново.")
            }
            tokens = updated
        }
        let expiring = isExpiring(tokens.accessToken)
        debugLog(
            "LimitsCodex: fetch start accountID=%@ expiring=%d refresh=%d",
            tokens.accountID ?? "nil", expiring ? 1 : 0, tokens.refreshToken == nil ? 0 : 1)
        if expiring { try refreshTokens() }
        var (status, data) = try usage(tokens, timeout: timeout)
        debugLog("LimitsCodex: usage status=%d body=%@", status, snippet(data))
        if status == 401 || status == 403 {
            try refreshTokens()
            (status, data) = try usage(tokens, timeout: timeout)
            debugLog("LimitsCodex: usage retry status=%d body=%@", status, snippet(data))
        }
        switch status {
        case 200..<300: break
        case 401, 403:
            throw UsageError.signIn("Вход в этот аккаунт Codex истёк. Войдите заново.")
        case 429: throw UsageError.retryLater(seconds: 300)
        default:
            throw UsageError.unavailable("ChatGPT не отдал лимиты Codex (код \(status)).")
        }
        return CodexClient.Reading(
            snapshot: try UsageParser.codexHTTP(data), auth: current,
            email: CodexClient.email(fromAuth: current))
    }

    private static func usage(_ tokens: Tokens, timeout: TimeInterval) throws -> (Int, Data) {
        var request = URLRequest(url: usageURL, timeoutInterval: timeout)
        request.setValue("Bearer \(tokens.accessToken)", forHTTPHeaderField: "Authorization")
        if let accountID = tokens.accountID {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
        return try send(request)
    }

    /// OAuth refresh; returns the whole `auth.json` with new tokens, other fields preserved.
    private static func refresh(auth: Data, timeout: TimeInterval) throws -> Data {
        guard var root = try? JSONSerialization.jsonObject(with: auth) as? [String: Any],
            var stored = root["tokens"] as? [String: Any],
            let refreshToken = stored["refresh_token"] as? String, !refreshToken.isEmpty
        else { throw UsageError.signIn("Вход в этот аккаунт Codex истёк. Войдите заново.") }
        var request = URLRequest(url: tokenURL, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_id": clientID, "grant_type": "refresh_token",
            "refresh_token": refreshToken, "scope": "openid profile email",
        ])
        let (status, data) = try send(request)
        debugLog("LimitsCodex: refresh status=%d body=%@", status, snippet(data, redact: true))
        if status == 400 || status == 401 || status == 403 {
            throw UsageError.signIn("Вход в этот аккаунт Codex истёк. Войдите заново.")
        }
        guard (200..<300).contains(status),
            let fresh = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let access = fresh["access_token"] as? String
        else {
            throw UsageError.unavailable("Не удалось обновить вход Codex. Проверьте интернет.")
        }
        stored["access_token"] = access
        if let value = fresh["refresh_token"] as? String { stored["refresh_token"] = value }
        if let value = fresh["id_token"] as? String { stored["id_token"] = value }
        root["tokens"] = stored
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        root["last_refresh"] = formatter.string(from: Date())
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted])
    }

    /// Debug-build diagnostics; appends to /tmp/limits-codex.log (never contains tokens).
    static func debugLog(_ format: String, _ args: CVarArg...) {
        #if DEBUG
            let enabled = true
        #else
            let enabled = false
        #endif
        guard enabled else { return }
        let line = "\(Date()) " + String(format: format, arguments: args) + "\n"
        let url = URL(fileURLWithPath: "/tmp/limits-codex.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: url)
        }
    }

    /// Short diagnostic excerpt of a response; token responses are reduced to their keys.
    private static func snippet(_ data: Data, redact: Bool = false) -> String {
        if redact {
            let keys = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.keys
            return keys.map { "keys=" + $0.sorted().joined(separator: ",") }
                ?? String(decoding: data.prefix(300), as: UTF8.self)
        }
        return String(decoding: data.prefix(600), as: UTF8.self)
    }

    /// Blocking request; callers already run on a detached utility task.
    private static func send(_ request: URLRequest) throws -> (Int, Data) {
        if Task<Never, Never>.isCancelled { throw CancellationError() }
        let semaphore = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<(Int, Data), Error> = .failure(
            UsageError.invalidResponse)
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else {
                result = .success(((response as? HTTPURLResponse)?.statusCode ?? 0, data ?? Data()))
            }
            semaphore.signal()
        }
        task.resume()
        semaphore.wait()
        switch result {
        case .success(let value):
            guard value.1.count <= 4_194_304 else { throw UsageError.invalidResponse }
            return value
        case .failure(let error):
            if error is UsageError { throw error }
            debugLog("LimitsCodex: network error %@", String(describing: error))
            throw UsageError.unavailable("Нет связи с ChatGPT. Проверьте подключение к интернету.")
        }
    }
}

extension UsageParser {
    /// Parses `GET /backend-api/wham/usage`.
    public static func codexHTTP(_ data: Data, now: Date = Date()) throws -> UsageSnapshot {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageError.invalidResponse
        }
        func windows(_ limit: [String: Any]?, id: String) -> [UsageWindow] {
            guard let limit else { return [] }
            var result: [UsageWindow] = []
            for (key, field) in [("primary", "primary_window"), ("secondary", "secondary_window")] {
                guard let w = limit[field] as? [String: Any],
                    let used = (w["used_percent"] as? NSNumber)?.doubleValue
                else { continue }
                let minutes = (w["limit_window_seconds"] as? NSNumber).map { $0.intValue / 60 }
                var reset = (w["reset_at"] as? NSNumber).map {
                    Date(timeIntervalSince1970: $0.doubleValue)
                }
                if reset == nil, let after = (w["reset_after_seconds"] as? NSNumber)?.doubleValue {
                    reset = now.addingTimeInterval(after)
                }
                result.append(
                    UsageWindow(
                        id: "\(id)-\(key)", title: UsageWindow.periodTitle(minutes: minutes),
                        usedPercent: used, durationMinutes: minutes, resetsAt: reset))
            }
            return result.sorted {
                ($0.durationMinutes ?? Int.max) < ($1.durationMinutes ?? Int.max)
            }
        }
        var groups: [UsageGroup] = []
        let main = windows(root["rate_limit"] as? [String: Any], id: "codex")
        if !main.isEmpty { groups.append(UsageGroup(id: "codex", title: "Codex", windows: main)) }
        for extra in root["additional_rate_limits"] as? [[String: Any]] ?? [] {
            let id =
                extra["metered_feature"] as? String ?? extra["limit_name"] as? String ?? "extra"
            let list = windows(extra["rate_limit"] as? [String: Any], id: id)
            if !list.isEmpty {
                groups.append(
                    UsageGroup(id: id, title: extra["limit_name"] as? String ?? id, windows: list))
            }
        }
        guard !groups.isEmpty else {
            throw UsageError.unavailable("Аккаунт не передал лимиты подписки.")
        }
        return UsageSnapshot(
            provider: "codex", plan: root["plan_type"] as? String, groups: groups, fetchedAt: now,
            source: "ChatGPT API")
    }
}
