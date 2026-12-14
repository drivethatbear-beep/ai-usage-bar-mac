import XCTest
@testable import AIUsageBar

final class ServiceSettingsTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "AIUsageBarTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testDefaultsEnableAllServicesInCanonicalOrderAndUseGrokBuildTitle() {
        let settings = ServiceSettings(defaults: defaults)
        XCTAssertEqual(settings.enabledServices, [.claude, .codex, .gemini, .grok, .opencode, .kimi])
        XCTAssertEqual(ServiceID.allCases.map(\.short), ["C", "G", "*", "X", "O", "K"])
        XCTAssertEqual(ServiceID.grok.title, "Grok · Grok Build")
        XCTAssertFalse(ServiceID.allCases.map(\.title).joined(separator: " ").contains("Cursor"))
        XCTAssertTrue(settings.showSystem)
        XCTAssertTrue(settings.allEnabled)
        XCTAssertTrue(settings.hasAnyVisibleItem)
    }

    func testTogglingServicesPersistsAndPreservesOrder() {
        let settings = ServiceSettings(defaults: defaults)
        XCTAssertFalse(settings.toggle(.codex))
        XCTAssertFalse(settings.toggle(.opencode))
        XCTAssertFalse(settings.toggle(.kimi))

        let reloaded = ServiceSettings(defaults: defaults)
        XCTAssertEqual(reloaded.enabledServices, [.claude, .gemini, .grok])
        XCTAssertFalse(reloaded.allEnabled)
        XCTAssertEqual(reloaded.toolTipText, "AI 사용량 (Claude · Gemini · Grok · Grok Build)")
    }

    func testLegacyShowSystemPreferenceIsPreserved() {
        defaults.set(false, forKey: "showSystem")
        let settings = ServiceSettings(defaults: defaults)
        XCTAssertFalse(settings.showSystem)
        XCTAssertEqual(settings.enabledServices.count, 6)
    }

    func testDisablingEverythingAndEnablingAll() {
        let settings = ServiceSettings(defaults: defaults)
        for id in ServiceID.allCases { settings.setEnabled(id, false) }
        settings.showSystem = false

        XCTAssertTrue(settings.enabledServices.isEmpty)
        XCTAssertFalse(settings.hasAnyVisibleItem)
        XCTAssertEqual(settings.toolTipText, "AI 사용량")

        settings.enableAll()
        XCTAssertEqual(settings.enabledServices, ServiceID.allCases)
        XCTAssertTrue(settings.showSystem)
        XCTAssertTrue(settings.allEnabled)
    }
}
