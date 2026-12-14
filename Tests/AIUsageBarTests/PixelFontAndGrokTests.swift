import AppKit
import XCTest
@testable import AIUsageBar

final class PixelFontAndGrokTests: XCTestCase {
    func testPixelFontRendersAIGlyphsAndLabelOnlyBadgeWidth() {
        XCTAssertFalse(PixelFont.dots("A").isEmpty)
        XCTAssertFalse(PixelFont.dots("I").isEmpty)
        XCTAssertEqual(PixelFont.columns("AI"), 7)

        let badge = PixelFont.menuBarImage([
            .init(label: "AI", labelColor: .white, columns: [])
        ])
        XCTAssertEqual(badge.size.width, 28)
        XCTAssertEqual(badge.size.height, 22)
    }

    @MainActor
    func testGrokWebStaysUninitializedWhenSuspendedAndUsesGrokBuildCopy() {
        GrokWeb.suspendIfLoaded()
        XCTAssertFalse(GrokWeb.isInitialized)

        let missing = GrokWeb.makeUsage(windows: [:], lastData: nil, resetAt: nil, needsLogin: true)
        XCTAssertEqual(missing.name, "Grok · Grok Build")
        XCTAssertEqual(missing.short, "X")
        XCTAssertEqual(missing.error, "Grok 연결 필요 — 메뉴/위젯 우클릭 ‘Grok 로그인…’")
        XCTAssertFalse((missing.error ?? "").contains("Cursor"))

        let now = Date()
        let active = GrokWeb.makeUsage(
            windows: ["credits": UsageWindow(label: "주간", usedPercent: 25, resetsAt: now.addingTimeInterval(3600))],
            lastData: now,
            resetAt: nil,
            needsLogin: false
        )
        XCTAssertEqual(active.name, "Grok · Grok Build")
        XCTAssertEqual(active.extras, ["Grok 앱 · Grok Build 공유 한도"])
        XCTAssertFalse(active.extras.joined(separator: " ").contains("Cursor"))
    }
}
