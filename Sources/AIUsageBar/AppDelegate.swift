import AppKit
import ServiceManagement
import SwiftUI

/// 선택된 AI 서비스만 표시·조회하고 꺼진 서비스의 백그라운드 조회를 중지하는 코디네이터.
@MainActor
final class UsageCoordinator {
    typealias Fetcher = @MainActor () async throws -> ProviderUsage

    let settings: ServiceSettings
    private(set) var lastRefresh: Date?
    private var usages: [ServiceID: ProviderUsage]
    private var blockedUntil: [ServiceID: Date] = [:]
    private var inFlight: Set<ServiceID> = []
    private let fetchers: [ServiceID: Fetcher]
    private let grokRefresh: @MainActor () -> Void
    private let grokSuspend: @MainActor () -> Void
    private let grokUsage: @MainActor () -> ProviderUsage
    var onChange: (() -> Void)?

    init(
        settings: ServiceSettings = ServiceSettings(),
        fetchers: [ServiceID: Fetcher]? = nil,
        grokRefresh: @escaping @MainActor () -> Void = { GrokWeb.shared.refresh() },
        grokSuspend: @escaping @MainActor () -> Void = { GrokWeb.suspendIfLoaded() },
        grokUsage: @escaping @MainActor () -> ProviderUsage = { GrokWeb.currentUsage() }
    ) {
        self.settings = settings
        self.usages = Dictionary(uniqueKeysWithValues: ServiceID.allCases.map { ($0, $0.initialUsage()) })
        self.fetchers = fetchers ?? [
            .claude: { try await ClaudeProvider.fetch() },
            .codex: { try await CodexProvider.fetch() },
            .gemini: { try await GeminiProvider.fetch() },
            .opencode: { try await OpenCodeProvider.fetch() },
            .kimi: { try await KimiProvider.fetch() },
        ]
        self.grokRefresh = grokRefresh
        self.grokSuspend = grokSuspend
        self.grokUsage = grokUsage
    }

    var visibleProviders: [ProviderUsage] {
        settings.enabledServices.map { id in
            id == .grok ? grokUsage() : (usages[id] ?? id.initialUsage())
        }
    }

    func refreshEnabled() async {
        await refresh(services: settings.enabledServices)
    }

    func refresh(services: [ServiceID]) async {
        let targets = services.filter { settings.isEnabled($0) && !inFlight.contains($0) }
        guard !targets.isEmpty else { return }

        var apiTargets: [ServiceID] = []
        for id in targets {
            if id == .grok {
                grokRefresh()
                lastRefresh = Date()
            } else {
                apiTargets.append(id)
            }
        }

        await withTaskGroup(of: Void.self) { group in
            for id in apiTargets {
                inFlight.insert(id)
                group.addTask { @MainActor in
                    await self.fetchSingle(id)
                }
            }
        }
        lastRefresh = Date()
        onChange?()
    }

    private func fetchSingle(_ id: ServiceID) async {
        defer { inFlight.remove(id) }
        guard blockedUntil[id].map({ $0 <= Date() }) ?? true,
              let fetcher = fetchers[id] else { return }
        do {
            var u = try await fetcher()
            u.fetchedAt = Date()
            usages[id] = u
            blockedUntil[id] = nil
        } catch {
            var old = usages[id] ?? id.initialUsage()
            old.error = error.localizedDescription
            old.stale = !old.windows.isEmpty
            if case FetchError.rateLimited(let until) = error { blockedUntil[id] = until }
            usages[id] = old
        }
    }

    @discardableResult
    func setServiceEnabled(_ id: ServiceID, _ enabled: Bool) -> Task<Void, Never>? {
        settings.setEnabled(id, enabled)
        if !enabled && id == .grok { grokSuspend() }
        onChange?()
        guard enabled else { return nil }
        return Task { await self.refresh(services: [id]) }
    }

    @discardableResult
    func toggleService(_ id: ServiceID) -> Task<Void, Never>? {
        setServiceEnabled(id, !settings.isEnabled(id))
    }

    @discardableResult
    func enableAll() -> Task<Void, Never>? {
        let newlyEnabled = ServiceID.allCases.filter { !settings.isEnabled($0) }
        settings.enableAll()
        onChange?()
        guard !newlyEnabled.isEmpty else { return nil }
        return Task { await self.refresh(services: newlyEnabled) }
    }

    func barGroups(system: SystemStats?, ink: NSColor, faint: NSColor) -> [PixelFont.BarGroup] {
        var groups: [PixelFont.BarGroup] = visibleProviders.map { p in
            let brand = Brand.nsColor(p.short)
            // 앞의 두 기간만 표시(Claude: 5시간 + 7일, 모델별 주간 창은 드롭다운에서)
            let cols = p.windows.prefix(2).map { w -> PixelFont.BarColumn in
                let pct = Int(w.remainingPercent.rounded())
                return .init(top: "\(pct)", topColor: pct < 10 ? .systemRed : brand,
                             bottom: w.resetsAt.map(Fmt.tinyCountdown) ?? "--", bottomColor: ink)
            }
            return .init(label: p.short, labelColor: brand,
                         columns: cols.isEmpty ? [.init(top: "--", topColor: faint, bottom: "--", bottomColor: faint)] : cols)
        }
        if let s = system {
            // M  위 = 사용률 %, 아래 = c(CPU) g(GPU) r(RAM)
            let cols: [PixelFont.BarColumn] = [("c", s.cpu, s.cpu), ("g", s.gpu, s.gpu), ("r", s.memPercent, s.memAlertLevel)].map { tag, v, alert in
                .init(top: v.map { "\(Int($0.rounded()))" } ?? "--", topColor: alert.map { loadNSColor($0, normal: ink) } ?? faint,
                      bottom: tag, bottomColor: faint)
            }
            groups.append(.init(label: "M", labelColor: ink, columns: cols))
        }
        if groups.isEmpty {
            // 모든 항목을 껐을 때도 메뉴 막대 아이콘을 클릭해 다시 켤 수 있도록 AI 배지를 남긴다.
            return [.init(label: "AI", labelColor: ink.withAlphaComponent(0.65), columns: [])]
        }
        return groups
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let initialSettings: ServiceSettings
    private lazy var coordinator = UsageCoordinator(
        settings: initialSettings,
        grokRefresh: { [weak self] in
            GrokWeb.shared.onUpdate = { [weak self] in self?.renderTitle() }
            GrokWeb.shared.refresh()
        },
        grokSuspend: { GrokWeb.suspendIfLoaded() },
        grokUsage: { GrokWeb.currentUsage() }
    )
    private var timers: [Timer] = []
    private let store = UsageStore()
    private var panel: UsagePanel?
    private let showPanelKey = "showPanel"
    private let monitor = SystemMonitor()
    private var system: SystemStats?
    private weak var activeMenu: NSMenu?
    private weak var activeCardItem: NSMenuItem?
    private weak var activeCardView: NSView?
    private weak var serviceActionSeparator: NSMenuItem?
    private weak var grokLoginItem: NSMenuItem?
    private weak var grokTimerItem: NSMenuItem?
    private weak var grokClearTimerItem: NSMenuItem?
    private weak var claudeLoginItem: NSMenuItem?
    private weak var kimiLoginItem: NSMenuItem?

    init(settings: ServiceSettings = ServiceSettings()) {
        self.initialSettings = settings
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.purgeLegacyCache()
        coordinator.onChange = { [weak self] in self?.renderTitle() }
        if coordinator.settings.showSystem { system = monitor.sample() }   // CPU 기준점(첫 값은 '--')
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu
        statusItem.autosaveName = "AIUsageBarItem"      // ⌘+드래그로 옮긴 위치 기억
        statusItem.button?.imagePosition = .imageOnly

        panel = UsagePanel(rootView: UsageWidgetView(
            store: store,
            onRefresh: { [weak self] in self?.refreshNow() },
            onToggleService: { [weak self] id in self?.handleToggleService(id) },
            onToggleSystem: { [weak self] in self?.toggleSystem() },
            onEnableAll: { [weak self] in self?.handleEnableAll() },
            onGrokTimer: { [weak self] in self?.setGrokTimer() },
            onGrokLogin: { [weak self] in self?.grokLogin() },
            onHide: { [weak self] in self?.togglePanel() }))
        if UserDefaults.standard.bool(forKey: showPanelKey) { panel?.orderFrontRegardless() }
        renderTitle()

        Task { await coordinator.refreshEnabled() }
        if CommandLine.arguments.contains("--grok-login") { grokLogin() }
        // 5분마다 활성 서비스만 데이터 갱신, 30초마다 카운트다운 표시만 갱신
        timers.append(Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.coordinator.refreshEnabled() }
        })
        timers.append(Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.renderTitle() }
        })
        // Mac 상태는 3초마다(켜져 있을 때만 가벼운 시스템 호출 사용)
        timers.append(Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleSystem() }
        })
    }

    /// 이전 버전이 URLSession 기본 캐시에 남긴 요청(토큰 포함)과 점검 로그를 지운다.
    private static func purgeLegacyCache() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AIUsageBar")
        for name in ["Cache.db", "Cache.db-shm", "Cache.db-wal", "fsCachedData", "grok-last.json"] {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    private func sampleSystem() {
        guard coordinator.settings.showSystem else { return }
        system = monitor.sample()
        renderTitle()
    }

    // MARK: - Menu bar (도트 글자: C32 G84 *90 X-- O98 K92)

    private func renderTitle() {
        let settings = coordinator.settings
        store.providers = coordinator.visibleProviders
        store.system = settings.showSystem ? system : nil
        store.enabledServices = Set(settings.enabledServices)
        store.showSystemEnabled = settings.showSystem
        store.now = Date()
        statusItem.button?.toolTip = settings.toolTipText

        // 이미지 안에서는 시스템 글자색이 메뉴 막대 밝기를 따르지 않으므로 직접 고른다.
        let dark = statusItem.button?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let ink = dark ? NSColor(white: 1, alpha: 0.9) : NSColor(white: 0, alpha: 0.8)
        let faint = ink.withAlphaComponent(0.35)
        let groups = coordinator.barGroups(system: settings.showSystem ? system : nil, ink: ink, faint: faint)
        statusItem.button?.image = PixelFont.menuBarImage(groups)
        syncServiceMenuItems()

        if let menu = activeMenu, let item = activeCardItem, let view = activeCardView {
            view.invalidateIntrinsicContentSize()
            view.layoutSubtreeIfNeeded()
            view.frame.size = view.fittingSize
            menu.itemChanged(item)
        }
    }

    // MARK: - Dropdown menu (열 때마다 새로 그림 → 카운트다운이 항상 최신)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let settings = coordinator.settings
        store.providers = coordinator.visibleProviders
        store.system = settings.showSystem ? system : nil
        store.enabledServices = Set(settings.enabledServices)
        store.showSystemEnabled = settings.showSystem
        store.now = Date()

        let card = NSHostingView(rootView: UsageWidgetView(store: store, embedded: true))
        card.frame.size = card.fittingSize
        let cardItem = NSMenuItem()
        cardItem.view = card
        menu.addItem(cardItem)
        activeMenu = menu
        activeCardItem = cardItem
        activeCardView = card
        menu.addItem(.separator())

        menu.addItem(action("지금 새로고침", #selector(refreshNow), key: "r"))

        let pickerItem = NSMenuItem(title: "표시할 서비스", action: nil, keyEquivalent: "")
        let pickerSubmenu = NSMenu()
        pickerSubmenu.autoenablesItems = false
        let pickerView = NSHostingView(rootView: ServicePickerMenuView(
            store: store,
            onToggleService: { [weak self] id in self?.handleToggleService(id) },
            onToggleSystem: { [weak self] in self?.toggleSystem() },
            onEnableAll: { [weak self] in self?.handleEnableAll() }
        ))
        pickerView.frame.size = pickerView.fittingSize
        let pickerHosted = NSMenuItem()
        pickerHosted.view = pickerView
        pickerSubmenu.addItem(pickerHosted)
        pickerItem.submenu = pickerSubmenu
        menu.addItem(pickerItem)

        let sep = NSMenuItem.separator()
        menu.addItem(sep)
        serviceActionSeparator = sep

        let gLogin = action("Grok 로그인…", #selector(grokLogin))
        let gTimer = action("Grok 리셋 타이머(수동)…", #selector(setGrokTimer))
        let gClear = action("Grok 타이머 해제", #selector(clearGrokTimer))
        let cLogin = action("Claude CLI 로그인…", #selector(claudeLogin))
        let kLogin = action("Kimi CLI 로그인…", #selector(kimiLogin))
        for item in [gLogin, gTimer, gClear, cLogin, kLogin] { menu.addItem(item) }
        grokLoginItem = gLogin
        grokTimerItem = gTimer
        grokClearTimerItem = gClear
        claudeLoginItem = cLogin
        kimiLoginItem = kLogin
        syncServiceMenuItems()

        menu.addItem(.separator())
        let widget = action("화면 위젯으로도 표시", #selector(togglePanel), key: "w")
        widget.state = panel?.isVisible == true ? .on : .off
        menu.addItem(widget)
        let login = action("로그인 시 자동 실행", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        if let t = coordinator.lastRefresh {
            let info = NSMenuItem(title: "마지막 갱신 \(Fmt.clock(t)) · 5분마다 자동", action: nil, keyEquivalent: "")
            info.isEnabled = false
            menu.addItem(info)
        }
        let quit = NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    func syncServiceMenuItems() {
        let settings = coordinator.settings
        let grokOn = settings.isEnabled(.grok)
        let claudeOn = settings.isEnabled(.claude)
        let kimiOn = settings.isEnabled(.kimi)
        grokLoginItem?.isHidden = !grokOn
        grokTimerItem?.isHidden = !grokOn
        grokClearTimerItem?.isHidden = !(grokOn && GrokTimer.resetAt != nil)
        claudeLoginItem?.isHidden = !claudeOn
        kimiLoginItem?.isHidden = !kimiOn
        serviceActionSeparator?.isHidden = !(grokOn || claudeOn || kimiOn)
    }

    func menuDidClose(_ menu: NSMenu) {
        if activeMenu === menu {
            activeMenu = nil
            activeCardItem = nil
            activeCardView = nil
            serviceActionSeparator = nil
            grokLoginItem = nil
            grokTimerItem = nil
            grokClearTimerItem = nil
            claudeLoginItem = nil
            kimiLoginItem = nil
        }
    }

    private func action(_ title: String, _ sel: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
        item.target = self
        return item
    }

    // MARK: - Actions

    @objc private func refreshNow() { Task { await coordinator.refreshEnabled() } }

    private func handleToggleService(_ id: ServiceID) {
        _ = coordinator.toggleService(id)
    }

    private func handleEnableAll() {
        let wasSystemOff = !coordinator.settings.showSystem
        _ = coordinator.enableAll()
        if wasSystemOff { system = monitor.sample() }
        renderTitle()
    }

    @objc private func togglePanel() {
        guard let panel else { return }
        if panel.isVisible { panel.orderOut(nil) } else { panel.orderFrontRegardless() }
        UserDefaults.standard.set(panel.isVisible, forKey: showPanelKey)
    }

    @objc private func toggleSystem() {
        let on = coordinator.settings.toggleSystem()
        system = on ? monitor.sample() : nil
        renderTitle()
    }

    @objc private func grokLogin() {
        GrokWeb.shared.onUpdate = { [weak self] in self?.renderTitle() }
        GrokWeb.shared.showLogin()
    }

    @objc func setGrokTimer() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Grok 리셋까지 남은 시간"
        alert.informativeText = "Grok에 표시된 대기 시간을 입력하세요.\n예: 2h30m · 90m · 1:45 · 3(시간) · 2시간 30분"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        field.placeholderString = "2h30m"
        alert.accessoryView = field
        alert.addButton(withTitle: "설정")
        alert.addButton(withTitle: "취소")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let secs = Fmt.parseDuration(field.stringValue) else { return showError("시간 형식을 읽을 수 없습니다: \(field.stringValue)") }
        GrokTimer.resetAt = Date().addingTimeInterval(secs)
        renderTitle()
    }

    @objc private func clearGrokTimer() { GrokTimer.resetAt = nil; renderTitle() }

    /// 터미널에서 `claude auth login`을 연다(.command 파일 방식이라 자동화 권한이 필요 없음).
    @objc private func claudeLogin() { openLoginCommand("claude-login.command", "claude auth login") }

    /// 터미널에서 `kimi login`을 연다.
    @objc private func kimiLogin() {
        openLoginCommand("kimi-login.command", "export PATH=\"$HOME/.kimi-code/bin:$PATH\"\nkimi login --region global")
    }

    private func openLoginCommand(_ name: String, _ command: String) {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AIUsageBar")
        let script = dir.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "#!/bin/zsh -l\n\(command)\necho\necho '완료되면 이 창을 닫고 AI Usage 메뉴에서 새로고침하세요.'\n"
                .write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch { showError(error.localizedDescription) }
    }

    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { showError("자동 실행 설정 실패: \(error.localizedDescription)") }
    }

    private func showError(_ message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = message
        alert.runModal()
    }
}
