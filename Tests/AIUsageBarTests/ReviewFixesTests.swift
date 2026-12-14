import AppKit
import XCTest
@testable import AIUsageBar

final class ReviewFixesTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("AIUsageBarKimiTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        tempDir = nil
        try super.tearDownWithError()
    }

    func testKimiConfigParsesCRLFCommentsAndRejectsUntrustedDomains() throws {
        // CRLF 줄바꿈 + 인라인 주석 + 공식 서브도메인 허용 확인
        let validToml = "[providers.\"managed:kimi-code\"]\r\n"
            + "base_url = \"https://api.kimi.ai/coding/v1/\" # inline comment\r\n"
            + "oauth_host = 'https://auth.kimi.ai/' # single quotes\r\n"
            + "key = \"oauth/custom-kimi\"\r\n"
        try validToml.write(to: tempDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let cfg = KimiProvider.config(homeDir: tempDir, envBaseURL: nil)
        XCTAssertEqual(cfg.baseURL, "https://api.kimi.ai/coding/v1")
        XCTAssertEqual(cfg.oauthHost, "https://auth.kimi.ai")
        XCTAssertEqual(cfg.tokenName, "custom-kimi")

        // 비공식 외부 도메인(토큰 유출 위험)과 잘못된 URL은 거부하고 공식 기본값을 유지해야 한다.
        let maliciousToml = "[providers.\"managed:kimi-code\"]\r\n"
            + "base_url = \"https://evil-kimi.ai.attacker.example/v1\"\r\n"
            + "oauth_host = \"https://attacker.example\"\r\n"
            + "key = \"oauth/../escape\"\r\n"
        try maliciousToml.write(to: tempDir.appendingPathComponent("config.toml"), atomically: true, encoding: .utf8)

        let safeCfg = KimiProvider.config(homeDir: tempDir, envBaseURL: "https://evil.example/ leak")
        XCTAssertEqual(safeCfg.baseURL, "https://api.kimi.com/coding/v1")
        XCTAssertEqual(safeCfg.oauthHost, "https://auth.kimi.com")
        XCTAssertEqual(safeCfg.tokenName, "kimi-code")
    }

    func testKimiLockStaleIntervalExceedsHTTPPostTimeoutAndRecoversTrulyStaleLock() async throws {
        XCTAssertGreaterThanOrEqual(KimiProvider.lockStaleInterval, 30)

        let cfg = KimiProvider.Config(baseURL: "https://api.kimi.ai/coding/v1", oauthHost: "https://auth.kimi.ai", tokenName: "kimi-code")
        let oauthDir = tempDir.appendingPathComponent("oauth")
        try FileManager.default.createDirectory(at: oauthDir, withIntermediateDirectories: true)
        let lockPath = oauthDir.appendingPathComponent("kimi-code.lock").path
        XCTAssertEqual(mkdir(lockPath, 0o755), 0)

        // 45초 지난 버려진 잠금은 회수하고 정상 실행되어야 한다.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-45)], ofItemAtPath: lockPath)
        let value = try await KimiProvider.withLock(cfg, homeDir: tempDir) { "recovered" }
        XCTAssertEqual(value, "recovered")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockPath))
    }

    @MainActor
    func testGrokWebTracksSuspendedStateAcrossSuspendAndRefresh() {
        let grok = GrokWeb()
        XCTAssertFalse(grok.isSuspended)

        grok.suspend()
        XCTAssertTrue(grok.isSuspended)

        // 로그인 창이 닫힐 때도 일시중지 상태면 재조회하지 않고 일시중지 상태를 유지해야 한다.
        grok.handleLoginWindowClose()
        XCTAssertTrue(grok.isSuspended)
    }

    @MainActor
    func testOpenDropdownMenuUpdatesServiceLoginItemsVisibilityImmediatelyOnToggle() {
        let suite = "AIUsageBarMenuSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let settings = ServiceSettings(defaults: defaults)
        settings.setEnabled(.kimi, false)
        settings.setEnabled(.grok, false)

        let delegate = AppDelegate(settings: settings)
        let menu = NSMenu()
        delegate.menuNeedsUpdate(menu)

        let kimiItem = menu.items.first { $0.title == "Kimi CLI 로그인…" }
        let grokItem = menu.items.first { $0.title == "Grok 로그인…" }
        XCTAssertNotNil(kimiItem)
        XCTAssertNotNil(grokItem)
        XCTAssertTrue(kimiItem?.isHidden ?? false)
        XCTAssertTrue(grokItem?.isHidden ?? false)

        // 메뉴가 열린 채로 Kimi를 켜면 닫았다 다시 열지 않아도 즉시 표시되어야 한다.
        settings.setEnabled(.kimi, true)
        delegate.syncServiceMenuItems()
        XCTAssertFalse(kimiItem?.isHidden ?? true)
        XCTAssertTrue(grokItem?.isHidden ?? false)
    }
}
