import Foundation
import SQLite3

private let home = FileManager.default.homeDirectoryForCurrentUser

enum HTTP {
    /// 캐시·쿠키 저장소가 없는 세션. URLSession.shared는 요청 헤더(토큰 포함)를
    /// ~/Library/Caches/AIUsageBar/Cache.db에 평문으로 남기므로 쓰지 않는다.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        return URLSession(configuration: c)
    }()

    static func getJSON(_ url: URL, headers: [String: String]) async throws -> [String: Any] {
        var req = URLRequest(url: url, timeoutInterval: 15)
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200..<300: break
        case 401, 403: throw FetchError.auth("")
        case 429:
            let retry = http?.value(forHTTPHeaderField: "retry-after").flatMap(Double.init) ?? 600
            throw FetchError.rateLimited(until: Date().addingTimeInterval(min(max(retry, 60), 3_600)))
        case let code: throw FetchError.http(code)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FetchError.parse }
        return obj
    }

    static func post(_ url: URL, body: Data, contentType: String, headers: [String: String] = [:]) async throws -> [String: Any] {
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        headers.forEach { req.setValue($1, forHTTPHeaderField: $0) }
        let (data, resp) = try await session.data(for: req)
        let http = resp as? HTTPURLResponse
        switch http?.statusCode ?? 0 {
        case 200..<300: break
        case 400, 401, 403: throw FetchError.auth("")
        case 429: throw FetchError.rateLimited(until: Date().addingTimeInterval(600))
        case let code: throw FetchError.http(code)
        }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw FetchError.parse }
        return obj
    }

    static func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }
}

/// 외부 명령을 실행하고 stdout을 반환한다. 토큰이 담길 수 있으므로 절대 로그로 남기지 않는다.
@discardableResult
func runCommand(_ path: String, _ args: [String], env: [String: String]? = nil) -> Data? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    if let env { p.environment = env }
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return p.terminationStatus == 0 ? data : nil
}

// MARK: - Claude (Claude Code CLI OAuth 토큰 → /api/oauth/usage)

enum ClaudeProvider {
    struct Credential { let token: String; let expiresAt: Date; let plan: String? }

    static let cliPaths = ["\(home.path)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]

    static func loadCredential() -> Credential? {
        var found: [Credential] = []
        if let d = runCommand("/usr/bin/security", ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
           let c = parse(d) { found.append(c) }
        if let d = try? Data(contentsOf: home.appendingPathComponent(".claude/.credentials.json")),
           let c = parse(d) { found.append(c) }
        return found.max { $0.expiresAt < $1.expiresAt }
    }

    private static func parse(_ data: Data) -> Credential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let o = root["claudeAiOauth"] as? [String: Any],
              let token = o["accessToken"] as? String else { return nil }
        let exp = HTTP.number(o["expiresAt"]).map { Date(timeIntervalSince1970: $0 / 1_000) } ?? .distantFuture
        return Credential(token: token, expiresAt: exp, plan: o["subscriptionType"] as? String)
    }

    /// 만료된 액세스 토큰을 CLI가 스스로 갱신하도록 `claude auth status`를 실행한다.
    /// (이 앱이 직접 refresh하면 refresh token이 회전돼 CLI 로그인이 깨지므로 하지 않는다.)
    static func nudgeCLI() async {
        guard let cli = cliPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
        await Task.detached {
            _ = runCommand(cli, ["auth", "status"], env: ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin"])
        }.value
    }

    static func label(_ key: String) -> String {
        switch key {
        case "five_hour": return "5시간"
        case "seven_day": return "주간"
        case "seven_day_opus": return "주간 Opus"
        case "seven_day_sonnet": return "주간 Sonnet"
        case "extra_usage": return "추가 사용량"
        default: return key.replacingOccurrences(of: "_", with: " ")
        }
    }

    static func fetch() async throws -> ProviderUsage {
        var cred = loadCredential()
        if cred.map({ $0.expiresAt < Date().addingTimeInterval(60) }) ?? true {
            await nudgeCLI()
            cred = loadCredential()
        }
        guard let c = cred, c.expiresAt > Date() else {
            throw FetchError.auth("Claude CLI 로그인 필요 — 메뉴의 ‘Claude CLI 로그인…’")
        }

        let json: [String: Any]
        do {
            json = try await HTTP.getJSON(URL(string: "https://api.anthropic.com/api/oauth/usage")!, headers: [
                "Authorization": "Bearer \(c.token)",
                "anthropic-beta": "oauth-2025-04-20",
                "Accept": "application/json",
            ])
        } catch FetchError.auth {
            throw FetchError.auth("Claude 토큰 거부됨 — ‘Claude CLI 로그인…’ 다시 실행")
        }

        var u = ProviderUsage(name: c.plan.map { "Claude (\($0.capitalized))" } ?? "Claude", short: "C")
        let order = ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet"]
        // 알려진 창과 seven_day_* 모델별 창만 표시(내부 코드명·추가 사용량 등은 제외)
        let keys = order.filter { json[$0] != nil }
            + json.keys.filter { !order.contains($0) && $0.hasPrefix("seven_day_") }.sorted()
        for key in keys {
            guard let w = json[key] as? [String: Any], let util = HTTP.number(w["utilization"]) else { continue }
            u.windows.append(UsageWindow(label: label(key), usedPercent: util,
                                         resetsAt: (w["resets_at"] as? String).flatMap(Fmt.parseISO)))
        }
        guard !u.windows.isEmpty else { throw FetchError.parse }
        return u
    }
}

// MARK: - ChatGPT (Codex 로그인 토큰 → /backend-api/wham/usage)

enum CodexProvider {
    static func label(seconds: Double?) -> String {
        guard let s = seconds else { return "한도" }
        switch Int(s) {
        case 18_000: return "5시간"
        case 86_400: return "일간"
        case 604_800: return "주간"
        default: return s >= 86_400 ? "\(Int(s / 86_400))일" : "\(Int(s / 3_600))시간"
        }
    }

    static func window(_ w: [String: Any]) -> UsageWindow {
        let reset = HTTP.number(w["reset_at"]).map { Date(timeIntervalSince1970: $0) }
            ?? HTTP.number(w["reset_after_seconds"]).map { Date().addingTimeInterval($0) }
        return UsageWindow(label: label(seconds: HTTP.number(w["limit_window_seconds"])),
                           usedPercent: HTTP.number(w["used_percent"]) ?? 0, resetsAt: reset)
    }

    static func fetch() async throws -> ProviderUsage {
        let dir = ProcessInfo.processInfo.environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? home.appendingPathComponent(".codex")
        guard let data = try? Data(contentsOf: dir.appendingPathComponent("auth.json")),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = root["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String else {
            throw FetchError.missing("Codex 로그인 정보 없음 — Codex 앱 또는 `codex login`")
        }
        var headers = ["Authorization": "Bearer \(access)", "User-Agent": "codex_cli_rs", "Accept": "application/json"]
        if let account = tokens["account_id"] as? String { headers["ChatGPT-Account-Id"] = account }

        let json: [String: Any]
        do {
            json = try await HTTP.getJSON(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: headers)
        } catch FetchError.auth {
            throw FetchError.auth("ChatGPT 토큰 만료 — Codex 앱/CLI를 한 번 실행")
        }

        let plan = (json["plan_type"] as? String).map { " (\($0.capitalized))" } ?? ""
        var u = ProviderUsage(name: "ChatGPT · Codex" + plan, short: "G")
        if let rl = json["rate_limit"] as? [String: Any] {
            for key in ["primary_window", "secondary_window"] {
                if let w = rl[key] as? [String: Any] { u.windows.append(window(w)) }
            }
        }
        if let credits = json["credits"] as? [String: Any], credits["has_credits"] as? Bool == true {
            if credits["unlimited"] as? Bool == true {
                u.extras.append("크레딧 무제한")
            } else if let bal = HTTP.number(credits["balance"]) {
                u.extras.append("크레딧 잔액 \(bal.formatted(.number.precision(.fractionLength(0))))")
            }
        }
        guard !u.windows.isEmpty || !u.extras.isEmpty else { throw FetchError.parse }
        return u
    }
}

// MARK: - 로컬 SQLite 읽기 도우미(읽기 전용)

enum SQLiteRead {
    /// 첫 행 첫 열을 문자열로 읽는다. 앱이 쓰는 중인 WAL DB도 읽기 전용으로 연다.
    static func string(_ path: String, _ sql: String) -> String? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1_000)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW, let c = sqlite3_column_text(stmt, 0) else { return nil }
        return String(cString: c)
    }
}

// MARK: - OpenCode Go (OpenCode에 연결된 Go API 키 → opencode.ai/zen/go/v1/usage)

enum OpenCodeProvider {
    private static var dataDir: URL {
        let env = ProcessInfo.processInfo.environment
        if let x = env["XDG_DATA_HOME"], x.hasPrefix("/") { return URL(fileURLWithPath: x).appendingPathComponent("opencode") }
        return home.appendingPathComponent(".local/share/opencode")
    }

    /// 키 찾는 순서: OPENCODE_API_KEY → OpenCode DB의 opencode-go 연결 → 예전 auth.json
    static func apiKey() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let k = env["OPENCODE_API_KEY"]?.trimmingCharacters(in: .whitespaces), !k.isEmpty { return k }
        let db = env["OPENCODE_DB"] ?? dataDir.appendingPathComponent("opencode.db").path
        if let raw = SQLiteRead.string(db, "SELECT value FROM credential WHERE integration_id = 'opencode-go' AND active = 1 ORDER BY time_updated DESC LIMIT 1"),
           let obj = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
           let k = obj["key"] as? String, !k.isEmpty { return k }
        if let d = try? Data(contentsOf: dataDir.appendingPathComponent("auth.json")),
           let root = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for id in ["opencode-go", "opencode"] {
                if let e = root[id] as? [String: Any], let k = e["key"] as? String, !k.isEmpty { return k }
            }
        }
        return nil
    }

    static func fetch() async throws -> ProviderUsage {
        guard let key = apiKey() else {
            throw FetchError.missing("OpenCode Go 연결 정보 없음 — OpenCode에서 Go 구독 연결")
        }
        let json: [String: Any]
        do {
            json = try await HTTP.getJSON(URL(string: "https://opencode.ai/zen/go/v1/usage")!, headers: [
                "Authorization": "Bearer \(key)",
                "Accept": "application/json",
            ])
        } catch FetchError.auth {
            throw FetchError.auth("OpenCode Go 키 거부됨 — OpenCode에서 Go 다시 연결")
        }
        guard let usage = json["usage"] as? [String: Any] else { throw FetchError.parse }

        var u = ProviderUsage(name: "OpenCode Go", short: "O")
        // percent는 0~100 단위(1 = 1%). rolling은 5시간 창이다.
        for (key, label) in [("rolling", "5시간"), ("weekly", "주간"), ("monthly", "월간")] {
            guard let w = usage[key] as? [String: Any], let pct = HTTP.number(w["percent"]) else { continue }
            u.windows.append(UsageWindow(label: label, usedPercent: min(max(pct, 0), 100),
                                         resetsAt: (w["resetsAt"] as? String).flatMap(Fmt.parseISO)))
            if let st = w["status"] as? String, st != "ok" { u.extras.append("\(label) 한도: \(st)") }
        }
        guard !u.windows.isEmpty else { throw FetchError.parse }
        return u
    }
}

// MARK: - Gemini (Antigravity 로그인 토큰 → cloudcode-pa fetchAvailableModels)
//
// Gemini CLI(개인용)는 종료되어 Antigravity로 이전됐다. 구독(Google AI Pro/Ultra) 쿼터는
// Antigravity가 쓰는 cloudcode-pa API에서 모델별 remainingFraction / resetTime으로 온다.

enum GeminiProvider {
    private static let tokenFile = home.appendingPathComponent(".gemini/jetski-standalone-oauth-token")
    /// 만료된 Antigravity 토큰을 갱신할 때 쓰는 OAuth 클라이언트(선택).
    /// 저장소에 비밀값을 넣지 않기 위해 환경 변수나 앱 설정에서 읽는다. 없으면 Antigravity 앱이
    /// 스스로 갱신해 둔 토큰만 사용한다. 설정 방법은 README의 Gemini 항목 참고.
    private static var oauthClient: (id: String, secret: String)? {
        let env = ProcessInfo.processInfo.environment, d = UserDefaults.standard
        guard let id = env["AIUSAGEBAR_GEMINI_CLIENT_ID"] ?? d.string(forKey: "geminiClientID"),
              let secret = env["AIUSAGEBAR_GEMINI_CLIENT_SECRET"] ?? d.string(forKey: "geminiClientSecret"),
              !id.isEmpty, !secret.isEmpty else { return nil }
        return (id, secret)
    }
    private static let api = "https://cloudcode-pa.googleapis.com/v1internal:"

    // 갱신한 액세스 토큰은 메모리에만 둔다(파일에 다시 쓰지 않음 → Antigravity 로그인에 영향 없음).
    private static var cachedToken: (value: String, expiry: Date)?
    private static var project: String?
    private static var plan: String?

    /// 최신 Antigravity는 토큰을 키체인(서비스 gemini · 계정 antigravity, go-keyring 형식)에 두고
    /// 예전 버전은 ~/.gemini 파일에 둔다. 둘 다 읽어 만료가 가장 늦은 쪽을 쓴다.
    private static func loadToken() -> [String: Any]? {
        var found: [[String: Any]] = []
        if let d = runCommand("/usr/bin/security", ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]),
           var s = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            let prefix = "go-keyring-base64:"
            if s.hasPrefix(prefix), let raw = Data(base64Encoded: String(s.dropFirst(prefix.count))) {
                s = String(decoding: raw, as: UTF8.self)
            }
            if let t = parse(Data(s.utf8)) { found.append(t) }
        }
        if let d = try? Data(contentsOf: tokenFile), let t = parse(d) { found.append(t) }
        func expiry(_ t: [String: Any]) -> Date { (t["expiry"] as? String).flatMap(Fmt.parseISO) ?? .distantPast }
        return found.max { expiry($0) < expiry($1) }
    }

    private static func parse(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["token"] as? [String: Any]
    }

    private static func accessToken() async throws -> String {
        if let t = cachedToken, t.expiry > Date().addingTimeInterval(120) { return t.value }
        guard let tok = loadToken() else {
            throw FetchError.missing("Antigravity 로그인 정보 없음 — Antigravity 앱에서 로그인")
        }
        if let at = tok["access_token"] as? String, let exp = (tok["expiry"] as? String).flatMap(Fmt.parseISO),
           exp > Date().addingTimeInterval(120) {
            cachedToken = (at, exp); return at
        }
        guard let refresh = tok["refresh_token"] as? String else { throw FetchError.auth("Antigravity 재로그인 필요") }
        guard let client = oauthClient else {
            throw FetchError.auth("Antigravity 토큰 만료 — Antigravity 앱을 한 번 실행하세요")
        }
        var form = URLComponents()
        form.queryItems = [.init(name: "client_id", value: client.id), .init(name: "client_secret", value: client.secret),
                           .init(name: "grant_type", value: "refresh_token"), .init(name: "refresh_token", value: refresh)]
        let json: [String: Any]
        do {
            json = try await HTTP.post(URL(string: "https://oauth2.googleapis.com/token")!,
                                       body: Data((form.percentEncodedQuery ?? "").utf8),
                                       contentType: "application/x-www-form-urlencoded")
        } catch FetchError.auth { throw FetchError.auth("Antigravity 로그인 만료 — Antigravity 앱에서 다시 로그인") }
        guard let at = json["access_token"] as? String else { throw FetchError.parse }
        cachedToken = (at, Date().addingTimeInterval(HTTP.number(json["expires_in"]) ?? 3_000))
        return at
    }

    static func fetch() async throws -> ProviderUsage {
        let token = try await accessToken()
        let headers = ["Authorization": "Bearer \(token)", "User-Agent": "antigravity/1.0 darwin/arm64"]
        func call(_ method: String, _ body: [String: Any]) async throws -> [String: Any] {
            do {
                return try await HTTP.post(URL(string: api + method)!, body: try JSONSerialization.data(withJSONObject: body),
                                           contentType: "application/json", headers: headers)
            } catch FetchError.auth {
                cachedToken = nil
                throw FetchError.auth("Gemini 쿼터 조회 거부됨 — Antigravity 앱에서 다시 로그인")
            }
        }
        if project == nil {
            let info = try await call("loadCodeAssist", ["metadata": ["ideType": "ANTIGRAVITY", "platform": "PLATFORM_UNSPECIFIED", "pluginType": "GEMINI"]])
            project = (info["cloudaicompanionProject"] as? String) ?? ((info["cloudaicompanionProject"] as? [String: Any])?["id"] as? String)
            plan = ((info["paidTier"] as? [String: Any]) ?? (info["currentTier"] as? [String: Any]))?["name"] as? String
        }
        let models = try await call("fetchAvailableModels", ["project": project ?? ""])["models"] as? [String: Any] ?? [:]

        // 모델들을 Pro / Flash / Claude 묶음으로 나누고, 묶음 안에서 가장 적게 남은 값을 쓴다.
        var groups: [String: (remaining: Double, reset: Date?)] = [:]
        for (id, value) in models {
            guard let m = value as? [String: Any], let name = m["displayName"] as? String,
                  let q = m["quotaInfo"] as? [String: Any], let frac = HTTP.number(q["remainingFraction"]) else { continue }
            let key: String
            if id.hasPrefix("claude") || name.hasPrefix("Claude") { key = "Claude (AG)" }
            else if name.contains("Image") { continue }
            else if name.contains("Pro") { key = "Gemini Pro" }
            else if name.contains("Flash") { key = "Gemini Flash" }
            else { continue }
            let reset = (q["resetTime"] as? String).flatMap(Fmt.parseISO)
            if let cur = groups[key], cur.remaining <= frac { continue }
            groups[key] = (frac, reset)
        }
        var u = ProviderUsage(name: plan.map { "Gemini (\($0))" } ?? "Gemini", short: "*")
        for key in ["Gemini Pro", "Gemini Flash", "Claude (AG)"] {
            guard let g = groups[key] else { continue }
            u.windows.append(UsageWindow(label: key.replacingOccurrences(of: "Gemini ", with: ""),
                                         usedPercent: (1 - g.remaining) * 100, resetsAt: g.reset))
        }
        guard !u.windows.isEmpty else { throw FetchError.parse }
        return u
    }
}

// MARK: - Grok 수동 리셋 타이머(웹 연결이 안 될 때의 대안)

enum GrokTimer {
    private static let key = "grokResetAt"

    static var resetAt: Date? {
        get {
            let t = UserDefaults.standard.double(forKey: key)
            guard t > 0 else { return nil }
            let d = Date(timeIntervalSince1970: t)
            return d > Date() ? d : nil
        }
        set { UserDefaults.standard.set(newValue?.timeIntervalSince1970 ?? 0, forKey: key) }
    }
}

// MARK: - Kimi Code (Kimi Code CLI OAuth 토큰 → <base_url>/usages)
//
// `kimi login`(kimi.com) 또는 `kimi login --region global`(kimi.ai)이 ~/.kimi-code/config.toml에
// API 주소·OAuth 호스트·토큰 이름을, ~/.kimi-code/credentials/<이름>.json에 토큰을 둔다.
// 액세스 토큰은 15분짜리라 이 앱도 갱신해야 한다. CLI와 같은 잠금(~/.kimi-code/oauth/<이름>.lock,
// proper-lockfile 형식의 디렉터리)을 잡고, 잠금 안에서 파일을 다시 읽은 뒤 갱신해 같은 파일에 원자적으로 쓴다.
// 그래서 회전된 refresh token을 CLI도 그대로 이어서 쓴다.

enum KimiProvider {
    private static let clientID = "17e5f671-d194-4dfb-9706-5516cb48c098"
    static let lockStaleInterval: TimeInterval = 30

    private static var kimiHome: URL {
        if let h = ProcessInfo.processInfo.environment["KIMI_CODE_HOME"], h.hasPrefix("/") { return URL(fileURLWithPath: h) }
        return home.appendingPathComponent(".kimi-code")
    }

    struct Config { let baseURL: String; let oauthHost: String; let tokenName: String }

    /// 공식 Kimi 도메인(kimi.ai / kimi.com 및 하위 도메인)의 HTTPS 주소만 허용한다.
    private static func allowedURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: #"/+$"#, with: "", options: .regularExpression)
        guard let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              url.user == nil, url.password == nil,
              let host = url.host?.lowercased(),
              host == "kimi.ai" || host == "kimi.com" || host.hasSuffix(".kimi.ai") || host.hasSuffix(".kimi.com") else {
            return nil
        }
        return trimmed
    }

    /// TOML 한 줄의 `=` 오른쪽에서 따옴표 리터럴 또는 인라인 주석(`#`) 이전 값을 추출한다.
    private static func parseTomlValue(_ raw: Substring) -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if let quote = s.first, quote == "\"" || quote == "'" {
            let rest = s.dropFirst()
            if let end = rest.firstIndex(of: quote) { return String(rest[..<end]) }
            return ""
        }
        if let hash = s.firstIndex(of: "#") {
            return s[..<hash].trimmingCharacters(in: .whitespaces)
        }
        return s
    }

    /// config.toml의 [providers."managed:kimi-code"] 블록에서 필요한 값만 읽는다.
    static func config(
        homeDir: URL? = nil,
        envBaseURL: String? = ProcessInfo.processInfo.environment["KIMI_CODE_BASE_URL"]
    ) -> Config {
        let root = homeDir ?? kimiHome
        let region = (try? String(contentsOf: root.appendingPathComponent("region"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let global = region == "global"
        var base = global ? "https://api.kimi.ai/coding/v1" : "https://api.kimi.com/coding/v1"
        var host = global ? "https://auth.kimi.ai" : "https://auth.kimi.com"
        var name = "kimi-code"
        if let toml = try? String(contentsOf: root.appendingPathComponent("config.toml"), encoding: .utf8) {
            var section = ""
            for raw in toml.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("[") { section = line; continue }
                guard section.hasPrefix("[providers.\"managed:kimi-code\""),
                      let eq = line.firstIndex(of: "=") else { continue }
                let k = line[..<eq].trimmingCharacters(in: .whitespaces)
                let v = parseTomlValue(line[line.index(after: eq)...])
                switch k {
                case "base_url":
                    if let valid = allowedURL(v) { base = valid }
                case "oauth_host":
                    if let valid = allowedURL(v) { host = valid }
                case "key" where v.hasPrefix("oauth/"):
                    let n = String(v.dropFirst("oauth/".count))
                    if !n.isEmpty, !n.contains("/"), !n.contains(".."), !n.hasPrefix(".") { name = n }
                default: break
                }
            }
        }
        if let b = envBaseURL, let valid = allowedURL(b) { base = valid }
        return Config(baseURL: base, oauthHost: host, tokenName: name)
    }

    private static func tokenFile(_ c: Config, homeDir: URL? = nil) -> URL {
        (homeDir ?? kimiHome).appendingPathComponent("credentials/\(c.tokenName).json")
    }

    private static func loadToken(_ c: Config) -> [String: Any]? {
        guard let d = try? Data(contentsOf: tokenFile(c)) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    private static func expiry(_ t: [String: Any]) -> Date {
        guard var e = HTTP.number(t["expires_at"]), e > 0 else { return .distantPast }
        if e > 1e12 { e /= 1_000 }
        return Date(timeIntervalSince1970: e)
    }

    /// CLI와 같은 proper-lockfile 잠금(디렉터리 mkdir). HTTP 타임아웃(20초)보다 긴 30초가 지나야 버려진 잠금으로 본다.
    static func withLock<T>(_ c: Config, homeDir: URL? = nil, _ body: () async throws -> T) async throws -> T {
        let dir = (homeDir ?? kimiHome).appendingPathComponent("oauth")
        let target = dir.appendingPathComponent(c.tokenName)
        let lock = target.path + ".lock"
        let ownerFile = lock + "/owner"
        let ownerToken = UUID().uuidString
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !fm.fileExists(atPath: target.path) { _ = fm.createFile(atPath: target.path, contents: nil) }
        var acquired = false
        for _ in 0..<20 {
            if mkdir(lock, 0o755) == 0 {
                try? ownerToken.write(toFile: ownerFile, atomically: true, encoding: .utf8)
                acquired = true
                break
            }
            if let m = (try? fm.attributesOfItem(atPath: lock))?[.modificationDate] as? Date,
               m < Date().addingTimeInterval(-lockStaleInterval) {
                try? fm.removeItem(atPath: lock); continue
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        guard acquired else { throw FetchError.auth("Kimi 토큰 갱신 대기 중 — 잠시 후 다시 시도") }
        defer {
            let currentOwner = try? String(contentsOfFile: ownerFile, encoding: .utf8)
            if currentOwner == nil || currentOwner == ownerToken {
                try? fm.removeItem(atPath: lock)
            }
        }
        return try await body()
    }

    private static func deviceHeaders() -> [String: String] {
        var h = ["X-Msh-Platform": "kimi_code_cli",
                 "X-Msh-Device-Name": Host.current().localizedName ?? "Mac",
                 "X-Msh-Device-Model": "Mac",
                 "X-Msh-Os-Version": ProcessInfo.processInfo.operatingSystemVersionString]
        if let v = runCommand("\(kimiHome.path)/bin/kimi", ["--version"]).flatMap({ String(data: $0, encoding: .utf8) })?
            .trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { h["X-Msh-Version"] = v }
        if let id = (try? String(contentsOf: kimiHome.appendingPathComponent("device_id"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty { h["X-Msh-Device-Id"] = id }
        // 헤더 값은 ASCII만 허용
        return h.mapValues { String($0.unicodeScalars.filter { $0.isASCII && $0.value >= 0x20 }) }
    }

    /// 1분 안에 만료될 토큰이면 잠금을 잡고 갱신해 파일에 다시 쓴다.
    private static func accessToken(_ c: Config) async throws -> String {
        guard let tok = loadToken(c), let at = tok["access_token"] as? String, !at.isEmpty else {
            throw FetchError.missing("Kimi 로그인 정보 없음 — 메뉴의 ‘Kimi CLI 로그인…’")
        }
        if expiry(tok) > Date().addingTimeInterval(60) { return at }
        return try await withLock(c) {
            guard let cur = loadToken(c) else { throw FetchError.missing("Kimi 로그인 정보 없음") }
            if expiry(cur) > Date().addingTimeInterval(60), let a = cur["access_token"] as? String { return a }  // 그새 CLI가 갱신함
            guard let refresh = cur["refresh_token"] as? String, !refresh.isEmpty else {
                throw FetchError.auth("Kimi 재로그인 필요 — 메뉴의 ‘Kimi CLI 로그인…’")
            }
            guard let tokenURL = URL(string: c.oauthHost + "/api/oauth/token") else { throw FetchError.parse }
            var form = URLComponents()
            form.queryItems = [.init(name: "client_id", value: clientID), .init(name: "grant_type", value: "refresh_token"),
                               .init(name: "refresh_token", value: refresh)]
            let body = (form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B")
            let json: [String: Any]
            do {
                json = try await HTTP.post(tokenURL, body: Data(body.utf8),
                                           contentType: "application/x-www-form-urlencoded",
                                           headers: deviceHeaders().merging(["Accept": "application/json"]) { $1 })
            } catch FetchError.auth {
                throw FetchError.auth("Kimi 로그인 만료 — 메뉴의 ‘Kimi CLI 로그인…’")
            }
            guard let na = json["access_token"] as? String, !na.isEmpty,
                  let nr = json["refresh_token"] as? String, !nr.isEmpty,
                  let ein = HTTP.number(json["expires_in"]), ein > 0 else { throw FetchError.parse }
            let wire: [String: Any] = ["access_token": na, "refresh_token": nr,
                                       "expires_at": Int(Date().timeIntervalSince1970) + Int(ein),
                                       "scope": json["scope"] as? String ?? cur["scope"] as? String ?? "",
                                       "token_type": json["token_type"] as? String ?? "Bearer",
                                       "expires_in": Int(ein)]
            var data = try JSONSerialization.data(withJSONObject: wire, options: [.prettyPrinted, .sortedKeys])
            data.append(0x0A)
            let file = tokenFile(c)
            let tmp = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).tmp.\(getpid())")
            try? FileManager.default.removeItem(at: tmp)
            guard FileManager.default.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                throw FetchError.missing("Kimi 토큰 저장 실패")
            }
            if rename(tmp.path, file.path) != 0 {
                try? FileManager.default.removeItem(at: tmp)
                throw FetchError.missing("Kimi 토큰 저장 실패")
            }
            return na
        }
    }

    static func fetch() async throws -> ProviderUsage {
        let c = config()
        let token = try await accessToken(c)
        guard let usagesURL = URL(string: c.baseURL + "/usages") else { throw FetchError.parse }
        let json: [String: Any]
        do {
            json = try await HTTP.getJSON(usagesURL, headers: [
                "Authorization": "Bearer \(token)",
                "Accept": "application/json",
            ])
        } catch FetchError.auth {
            throw FetchError.auth("Kimi 토큰 거부됨 — 메뉴의 ‘Kimi CLI 로그인…’")
        }
        guard let usages = json["usages"] as? [String: Any] else { throw FetchError.parse }

        var u = ProviderUsage(name: c.baseURL.contains("kimi.ai") ? "Kimi Code (kimi.ai)" : "Kimi Code", short: "K")
        // used_ratio는 0~1 비율이다.
        for (key, label) in [("limit_5h", "5시간"), ("limit_7d", "주간"), ("limit_month_total", "월간")] {
            guard let w = usages[key] as? [String: Any], let ratio = HTTP.number(w["used_ratio"]) else { continue }
            u.windows.append(UsageWindow(label: label, usedPercent: min(max(ratio * 100, 0), 100),
                                         resetsAt: (w["reset_time"] as? String).flatMap(Fmt.parseISO)))
        }
        // 부스터(추가 충전) 잔액. amount는 1센트 = 1e6 고정소수점.
        if let wallet = json["boosterWallet"] as? [String: Any],
           let bal = wallet["balance"] as? [String: Any], bal["type"] as? String == "BOOSTER",
           let left = HTTP.number(bal["amountLeft"]) {
            u.extras.append(String(format: "부스터 잔액 $%.2f", left / 1e6 / 100))
        }
        guard !u.windows.isEmpty else { throw FetchError.parse }
        return u
    }
}
