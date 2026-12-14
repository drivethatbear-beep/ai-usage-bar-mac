import AppKit
import SwiftUI

@MainActor
final class UsageStore: ObservableObject {
    @Published var providers: [ProviderUsage] = []
    @Published var now = Date()
    @Published var system: SystemStats?
    @Published var enabledServices: Set<ServiceID> = Set(ServiceID.allCases)
    @Published var showSystemEnabled = true

    var allEnabled: Bool {
        enabledServices.count == ServiceID.allCases.count && showSystemEnabled
    }
}

/// 사용률(높을수록 나쁨) 색: 90% 이상 빨강 · 70% 이상 주황
func loadColor(_ used: Double, normal: Color) -> Color {
    used >= 90 ? .red : used >= 70 ? .orange : normal
}

func loadNSColor(_ used: Double, normal: NSColor) -> NSColor {
    used >= 90 ? .systemRed : used >= 70 ? .systemOrange : normal
}

func levelColor(_ remaining: Double) -> Color {
    remaining < 10 ? .red : remaining < 30 ? .orange : .green
}

func levelNSColor(_ remaining: Double) -> NSColor {
    remaining < 10 ? .systemRed : remaining < 30 ? .systemOrange : .labelColor
}

private let mono = Font.system(size: 10, design: .monospaced)

/// 도트 디자인 사용량 카드. 드롭다운 메뉴 안(embedded)과 떠 있는 위젯에서 같이 쓴다.
struct UsageWidgetView: View {
    @ObservedObject var store: UsageStore
    var embedded = false
    var onRefresh: () -> Void = {}
    var onToggleService: (ServiceID) -> Void = { _ in }
    var onToggleSystem: () -> Void = {}
    var onEnableAll: () -> Void = {}
    var onGrokTimer: () -> Void = {}
    var onGrokLogin: () -> Void = {}
    var onHide: () -> Void = {}

    var body: some View {
        let content = VStack(alignment: .leading, spacing: 10) {
            if store.providers.isEmpty && store.system == nil {
                Text("표시할 항목이 없습니다 — ‘표시할 서비스’에서 선택하세요.")
                    .font(mono)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
            ForEach(store.providers, id: \.short) { p in
                ProviderBlock(p: p)
                if p.short != store.providers.last?.short { DottedDivider() }
            }
            if let s = store.system {
                if !store.providers.isEmpty { DottedDivider() }
                SystemBlock(s: s)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, embedded ? 8 : 12)
        .frame(width: 320, alignment: .leading)
        .id(store.now)   // 30초마다 카운트다운 다시 그림

        if embedded {
            content
        } else {
            content
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.12)))
                .contextMenu {
                    Button("지금 새로고침", action: onRefresh)
                    Menu("표시할 서비스") {
                        ForEach(ServiceID.allCases, id: \.self) { id in
                            Toggle(id.title, isOn: Binding(
                                get: { store.enabledServices.contains(id) },
                                set: { _ in onToggleService(id) }
                            ))
                        }
                        Divider()
                        Toggle("Mac 상태 (CPU · GPU · 메모리)", isOn: Binding(
                            get: { store.showSystemEnabled },
                            set: { _ in onToggleSystem() }
                        ))
                        if !store.allEnabled {
                            Divider()
                            Button("모두 표시", action: onEnableAll)
                        }
                    }
                    if store.enabledServices.contains(.grok) {
                        Divider()
                        Button("Grok 로그인…", action: onGrokLogin)
                        Button("Grok 리셋 타이머(수동)…", action: onGrokTimer)
                    }
                    Divider()
                    Button("위젯 숨기기", action: onHide)
                }
        }
    }
}

/// 드롭다운의 '표시할 서비스' 하위 메뉴. 클릭해도 메뉴가 닫히지 않아 여러 항목을 연속으로 켜고 끌 수 있다.
struct ServicePickerMenuView: View {
    @ObservedObject var store: UsageStore
    var onToggleService: (ServiceID) -> Void
    var onToggleSystem: () -> Void
    var onEnableAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ServiceID.allCases, id: \.self) { id in
                ServiceToggleRow(
                    title: id.title,
                    short: id.short == "*" ? "✦" : id.short,
                    dotColor: Brand.color(id.short),
                    isOn: store.enabledServices.contains(id),
                    action: { onToggleService(id) }
                )
            }
            Divider().padding(.vertical, 3)
            ServiceToggleRow(
                title: "Mac 상태 (CPU · GPU · 메모리)",
                short: "M",
                dotColor: Color.primary.opacity(0.75),
                isOn: store.showSystemEnabled,
                action: onToggleSystem
            )
            Divider().padding(.vertical, 3)
            ServiceActionRow(title: "모두 표시", enabled: !store.allEnabled, action: onEnableAll)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .frame(width: 248)
    }
}

private struct ServiceToggleRow: View {
    let title: String
    let short: String
    let dotColor: Color
    let isOn: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .semibold))
                    .opacity(isOn ? 1 : 0)
                    .frame(width: 13)
                Circle()
                    .fill(hovering ? Color.white : dotColor)
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(short)
                    .font(mono)
                    .foregroundStyle(hovering ? Color.white.opacity(0.8) : .secondary)
            }
            .foregroundStyle(hovering ? Color.white : .primary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(hovering ? Color.accentColor : .clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct ServiceActionRow: View {
    let title: String
    let enabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: { if enabled { action() } }) {
            HStack(spacing: 7) {
                Color.clear.frame(width: 13, height: 11)
                Text(title)
                    .font(.system(size: 13))
                Spacer()
            }
            .foregroundStyle(!enabled ? Color.secondary.opacity(0.5) : (hovering ? Color.white : .primary))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(enabled && hovering ? Color.accentColor : .clear)
            )
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
    }
}

private struct DottedDivider: View {
    var body: some View {
        Line().stroke(style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [0.1, 4]))
            .foregroundStyle(.primary.opacity(0.25)).frame(height: 2)
    }
    struct Line: Shape {
        func path(in r: CGRect) -> Path { Path { $0.move(to: CGPoint(x: 0, y: r.midY)); $0.addLine(to: CGPoint(x: r.maxX, y: r.midY)) } }
    }
}

private struct ProviderBlock: View {
    let p: ProviderUsage

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Circle().fill(Brand.color(p.short)).frame(width: 8, height: 8)
                Text(p.name.uppercased()).font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(Brand.color(p.short))
                if p.stale { Text("· 이전 데이터").font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary) }
                Spacer()
                headline
            }
            ForEach(Array(p.windows.enumerated()), id: \.offset) { _, w in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(w.label).font(mono).lineLimit(1).frame(width: 78, alignment: .leading)
                        DotBar(remaining: w.remainingPercent, color: w.remainingPercent < 10 ? .red : Brand.color(p.short))
                        Spacer(minLength: 0)
                        Text("\(Int(w.remainingPercent.rounded()))%").font(mono.monospacedDigit()).frame(width: 34, alignment: .trailing)
                    }
                    if let r = w.resetsAt {
                        (Text("↻ 리셋까지 ") + Text(Fmt.remaining(r)).bold() + Text(" · \(Fmt.clock(r))"))
                            .font(mono).foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(p.extras, id: \.self) { Text($0).font(mono).foregroundStyle(.secondary) }
            if let e = p.error {
                Text("⚠︎ \(e)").font(mono).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var headline: some View {
        if let w = p.windows.min(by: { $0.remainingPercent < $1.remainingPercent }) {
            if w.label == "한도 도달", let r = w.resetsAt {
                PixelText(text: Fmt.shortCountdown(r), color: .red)
            } else {
                PixelText(text: "\(Int(w.remainingPercent.rounded()))%", color: w.remainingPercent < 10 ? .red : Brand.color(p.short))
            }
        } else {
            PixelText(text: "--", color: .secondary)
        }
    }
}

/// 이 Mac의 CPU · GPU · 메모리 · 열 상태. 막대는 '사용한' 양을 채운다.
private struct SystemBlock: View {
    let s: SystemStats
    private let tint = Color.primary.opacity(0.75)

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Circle().fill(tint).frame(width: 8, height: 8)
                Text("MAC · \(s.chip.uppercased())").font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint).lineLimit(1)
                Spacer()
            }
            row("CPU", s.cpu, detail: nil)
            row("GPU", s.gpu, detail: s.gpuMemory.map { "GPU 메모리 \(SystemStats.gb($0)) GB" })
            row("메모리", s.memPercent, alert: s.memAlertLevel,
                detail: "\(SystemStats.gb(s.memUsed)) / \(SystemStats.gb(s.memTotal)) GB · 압박 \(s.pressureLabel)"
                    + (s.swapUsed > 0 ? " · 스왑 \(SystemStats.gb(s.swapUsed)) GB" : ""))
            Text("열 상태 \(s.thermalLabel)").font(mono)
                .foregroundStyle(s.thermal == .serious || s.thermal == .critical ? .orange : .secondary)
        }
    }

    @ViewBuilder private func row(_ label: String, _ used: Double?, alert: Double? = nil, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(label).font(mono).lineLimit(1).frame(width: 78, alignment: .leading)
                DotBar(remaining: used ?? 0, color: loadColor(alert ?? used ?? 0, normal: tint))
                Spacer(minLength: 0)
                Text(used.map { "\(Int($0.rounded()))%" } ?? "--").font(mono.monospacedDigit()).frame(width: 34, alignment: .trailing)
            }
            if let detail { Text(detail).font(mono).foregroundStyle(.secondary) }
        }
    }
}

/// 모든 데스크톱(스페이스)에 떠 있고, 포커스를 뺏지 않는 테두리 없는 창.
final class UsagePanel: NSPanel {
    init(rootView: some View) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 320),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true

        let host = NSHostingController(rootView: rootView)
        host.sizingOptions = [.preferredContentSize]
        contentViewController = host

        if !setFrameUsingName("AIUsagePanel"), let screen = NSScreen.main {
            let v = screen.visibleFrame
            setFrameTopLeftPoint(NSPoint(x: v.maxX - 336, y: v.maxY - 12))
        }
        setFrameAutosaveName("AIUsagePanel")
    }

    override var canBecomeKey: Bool { true }
}
