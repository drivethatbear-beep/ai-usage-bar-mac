import AppKit
import XCTest
@testable import AIUsageBar

@MainActor
final class UsageCoordinatorTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var settings: ServiceSettings!

    override func setUp() {
        super.setUp()
        suiteName = "AIUsageBarCoordinatorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        settings = ServiceSettings(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        settings = nil
        defaults = nil
        super.tearDown()
    }

    func testRefreshSkipsDisabledServicesAndHidesThemFromVisibleProviders() async {
        settings.setEnabled(.codex, false)
        settings.setEnabled(.grok, false)
        settings.setEnabled(.opencode, false)

        var counts: [ServiceID: Int] = [:]
        var grokRefreshes = 0
        var grokSuspends = 0

        let coordinator = UsageCoordinator(
            settings: settings,
            fetchers: Dictionary(uniqueKeysWithValues: ServiceID.allCases.filter { $0 != .grok }.map { id in
                (id, { @MainActor in
                    counts[id, default: 0] += 1
                    return ProviderUsage(name: id.title, short: id.short, windows: [
                        UsageWindow(label: "주간", usedPercent: 20, resetsAt: nil)
                    ])
                })
            }),
            grokRefresh: { grokRefreshes += 1 },
            grokSuspend: { grokSuspends += 1 },
            grokUsage: { ProviderUsage(name: ServiceID.grok.title, short: "X") }
        )

        await coordinator.refreshEnabled()

        XCTAssertEqual(counts[.claude], 1)
        XCTAssertEqual(counts[.gemini], 1)
        XCTAssertEqual(counts[.kimi], 1)
        XCTAssertNil(counts[.codex])
        XCTAssertNil(counts[.opencode])
        XCTAssertEqual(grokRefreshes, 0)
        XCTAssertEqual(grokSuspends, 0)
        XCTAssertEqual(coordinator.visibleProviders.map(\.short), ["C", "*", "K"])
    }

    func testTurningOffGrokSuspendsBackgroundWebViewAndTurningOnServiceFetchesOnlyThatService() async {
        var counts: [ServiceID: Int] = [:]
        var grokRefreshes = 0
        var grokSuspends = 0

        let coordinator = UsageCoordinator(
            settings: settings,
            fetchers: Dictionary(uniqueKeysWithValues: ServiceID.allCases.filter { $0 != .grok }.map { id in
                (id, { @MainActor in
                    counts[id, default: 0] += 1
                    return ProviderUsage(name: id.title, short: id.short, windows: [
                        UsageWindow(label: "5시간", usedPercent: 10, resetsAt: nil)
                    ])
                })
            }),
            grokRefresh: { grokRefreshes += 1 },
            grokSuspend: { grokSuspends += 1 },
            grokUsage: { ProviderUsage(name: ServiceID.grok.title, short: "X") }
        )

        await coordinator.refreshEnabled()
        XCTAssertEqual(counts[.claude], 1)
        XCTAssertEqual(grokRefreshes, 1)

        // Grok과 Claude를 끄면 Grok 웹뷰가 즉시 일시중지되고 목록에서 제외된다.
        _ = coordinator.setServiceEnabled(.grok, false)
        _ = coordinator.setServiceEnabled(.claude, false)
        XCTAssertEqual(grokSuspends, 1)
        XCTAssertFalse(coordinator.visibleProviders.map(\.short).contains("X"))
        XCTAssertFalse(coordinator.visibleProviders.map(\.short).contains("C"))

        // Claude만 다시 켜면 다른 서비스는 재호출하지 않고 Claude만 즉시 조회한다.
        let task = coordinator.setServiceEnabled(.claude, true)
        await task?.value
        XCTAssertEqual(counts[.claude], 2)
        XCTAssertEqual(counts[.codex], 1)
        XCTAssertEqual(counts[.gemini], 1)
        XCTAssertEqual(grokRefreshes, 1)
        XCTAssertEqual(coordinator.visibleProviders.first?.short, "C")
    }

    func testEnablingSecondServiceWhileFirstIsInFlightDoesNotDropFetch() async {
        for id in ServiceID.allCases { settings.setEnabled(id, false) }

        var claudeStarted: CheckedContinuation<Void, Never>?
        var releaseClaude: CheckedContinuation<Void, Never>?
        var geminiCalls = 0

        let coordinator = UsageCoordinator(
            settings: settings,
            fetchers: [
                .claude: {
                    await withCheckedContinuation { cont in
                        Task { @MainActor in
                            releaseClaude = cont
                            claudeStarted?.resume()
                        }
                    }
                    return ProviderUsage(name: "Claude", short: "C", windows: [
                        UsageWindow(label: "5시간", usedPercent: 15, resetsAt: nil)
                    ])
                },
                .gemini: { @MainActor in
                    geminiCalls += 1
                    return ProviderUsage(name: "Gemini", short: "*", windows: [
                        UsageWindow(label: "Pro", usedPercent: 5, resetsAt: nil)
                    ])
                }
            ],
            grokRefresh: {},
            grokSuspend: {},
            grokUsage: { ProviderUsage(name: ServiceID.grok.title, short: "X") }
        )

        var task1: Task<Void, Never>?
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            claudeStarted = started
            task1 = coordinator.setServiceEnabled(.claude, true)
        }

        // Claude가 아직 네트워크 대기 중일 때 Gemini를 켜도 조회가 무시되지 않아야 한다.
        let task2 = coordinator.setServiceEnabled(.gemini, true)
        await task2?.value
        XCTAssertEqual(geminiCalls, 1)

        releaseClaude?.resume()
        await task1?.value
        XCTAssertEqual(coordinator.visibleProviders.map(\.short), ["C", "*"])
    }

    func testBarGroupsFallsBackToClickableAIBadgeWhenEverythingDisabled() {
        for id in ServiceID.allCases { settings.setEnabled(id, false) }
        settings.showSystem = false

        let coordinator = UsageCoordinator(
            settings: settings,
            fetchers: [:],
            grokRefresh: {},
            grokSuspend: {},
            grokUsage: { ProviderUsage(name: ServiceID.grok.title, short: "X") }
        )

        let groups = coordinator.barGroups(system: nil, ink: .white, faint: .gray)
        XCTAssertEqual(groups.count, 1)
        XCTAssertEqual(groups.first?.label, "AI")
        XCTAssertTrue(groups.first?.columns.isEmpty ?? false)
    }
}
