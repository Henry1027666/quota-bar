import AppKit
import Charts
import ServiceManagement
import SwiftUI

private struct ProviderTabFrames: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]

    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct DashboardView: View {
    static let panelSize = CGSize(width: 468, height: 624)
    static let settingsSize = CGSize(width: panelSize.width, height: 332)
    private static let activityHeight: CGFloat = 202
    private static let panelInset: CGFloat = 16

    @ObservedObject var store: QuotaStore
    private let onResize: (CGSize) -> Void
    @State private var selection: ProviderKind?
    @State private var period: TrendPeriod = .all
    @State private var showSettings = false
    @State private var hoveredKind: ProviderKind?
    @State private var tabFrames: [String: CGRect] = [:]
    @State private var dragPagePosition: CGFloat?
    @GestureState private var isDraggingProvider = false
    @State private var providerCardHeight: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: QuotaStore,
        initialSelection: ProviderKind? = nil,
        initialShowSettings: Bool = false,
        onResize: @escaping (CGSize) -> Void = { _ in }
    ) {
        self.store = store
        self.onResize = onResize
        _selection = State(initialValue: initialSelection)
        _showSettings = State(initialValue: initialShowSettings)
    }

    private var visibleKinds: [ProviderKind] {
        sortedVisibleKinds(states: store.states)
    }

    private var selectedKind: ProviderKind? {
        selection.flatMap { visibleKinds.contains($0) ? $0 : nil }
    }

    private var pageKinds: [ProviderKind?] { [nil] + visibleKinds }

    private var selectedPageIndex: Int {
        guard let selectedKind, let index = visibleKinds.firstIndex(of: selectedKind) else { return 0 }
        return index + 1
    }

    private var pagePosition: CGFloat {
        dragPagePosition ?? CGFloat(selectedPageIndex)
    }

    private var highlightedKind: ProviderKind? {
        let index = min(max(Int(pagePosition.rounded()), 0), max(pageKinds.count - 1, 0))
        return pageKinds[index]
    }

    var body: some View {
        ZStack {
            if showSettings {
                SettingsView(store: store, onDone: { setSettings(false) })
                    .transition(reduceMotion ? .identity : .move(edge: .trailing).combined(with: .opacity))
            } else {
                VStack(spacing: 0) {
                    header.padding(.bottom, 12)
                    providerPager
                }
                .transition(reduceMotion ? .identity : .move(edge: .leading).combined(with: .opacity))
            }
        }
        .padding(Self.panelInset)
        .animation(reduceMotion ? nil : AppMotion.page, value: showSettings)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await store.refresh() }
        .onChange(of: visibleKinds) { _, kinds in
            dragPagePosition = nil
            if let selection, !kinds.contains(selection) { self.selection = nil }
        }
        .onChange(of: isDraggingProvider) { _, dragging in
            if !dragging, dragPagePosition != nil { select(selectedKind) }
        }
        .onPreferenceChange(ProviderCardHeight.self) { providerCardHeight = ceil($0) }
    }

    private func setSettings(_ presented: Bool) {
        withAnimation(reduceMotion ? nil : AppMotion.page) {
            showSettings = presented
            onResize(presented ? Self.settingsSize : Self.panelSize)
        }
    }

    private func select(_ kind: ProviderKind?) {
        withAnimation(reduceMotion ? nil : AppMotion.selection) {
            selection = kind
            dragPagePosition = nil
        }
    }

    private var providerPager: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let position = reduceMotion ? CGFloat(selectedPageIndex) : pagePosition
            ZStack(alignment: .topLeading) {
                ForEach(pageKinds, id: \.self) { kind in
                    let index = pageKinds.firstIndex(of: kind) ?? 0
                    let distance = CGFloat(index) - position
                    let progress = 1 - min(abs(distance), 1)
                    let visibility = progress * progress * (3 - 2 * progress)
                    providerPage(kind, viewportHeight: size.height)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(reduceMotion ? 1 : 0.985 + 0.015 * visibility)
                        .offset(x: reduceMotion ? 0 : min(max(distance, -1), 1) * size.width * 0.16)
                        .opacity(visibility)
                        .allowsHitTesting(kind == selectedKind && dragPagePosition == nil)
                        .accessibilityHidden(kind != selectedKind)
                }
            }
            .clipped()
        }
    }

    private func providerPage(_ kind: ProviderKind?, viewportHeight: CGFloat) -> some View {
        ScrollView {
            if visibleKinds.isEmpty {
                ContentUnavailableView(
                    "未发现可用厂商",
                    systemImage: "chart.bar.xaxis",
                    description: Text("登录 Codex、Kimi Code 或 DeepSeek Harness。")
                )
                .frame(minHeight: viewportHeight)
            } else {
                ProviderPageLayout(viewportHeight: viewportHeight, minimumActivityHeight: Self.activityHeight) {
                    VStack(spacing: 10) {
                        if let kind {
                            providerContent(kind)
                        } else {
                            overview
                        }
                    }
                    activity(kinds: kind.map { [$0] } ?? visibleKinds)
                }
            }
        }
        .scrollIndicators(.never, axes: .vertical)
        .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
        .defaultScrollAnchor(.top)
    }

    private var selectionFrame: CGRect? {
        interpolatedTabFrame(at: pagePosition)
    }

    private var providerDragGesture: some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("provider-switcher"))
            .updating($isDraggingProvider) { _, isDragging, _ in
                isDragging = true
            }
            .onChanged { drag in
                dragPagePosition = providerPosition(for: drag)
            }
            .onEnded { drag in
                guard let position = providerPosition(for: drag) else { return }
                select(pageKinds[Int(position.rounded())])
            }
    }

    private func providerPosition(for drag: DragGesture.Value) -> CGFloat? {
        guard let selectedFrame = tabFrames[tabID(selectedKind)] else { return nil }
        let centerX = selectedFrame.contains(drag.startLocation)
            ? selectedFrame.midX + drag.translation.width
            : drag.location.x
        return pagePosition(forCenterX: centerX)
    }

    private func tabID(_ kind: ProviderKind?) -> String {
        kind?.rawValue ?? "overview"
    }

    private func interpolatedTabFrame(at position: CGFloat) -> CGRect? {
        let frames = pageKinds.compactMap { tabFrames[tabID($0)] }
        guard frames.count == pageKinds.count, !frames.isEmpty else { return nil }
        let clamped = min(max(position, 0), CGFloat(frames.count - 1))
        let lower = Int(clamped.rounded(.down))
        let upper = Int(clamped.rounded(.up))
        let fraction = clamped - CGFloat(lower)
        let first = frames[lower]
        let second = frames[upper]
        return CGRect(
            x: first.minX + (second.minX - first.minX) * fraction,
            y: first.minY + (second.minY - first.minY) * fraction,
            width: first.width + (second.width - first.width) * fraction,
            height: first.height + (second.height - first.height) * fraction
        )
    }

    private func pagePosition(forCenterX centerX: CGFloat) -> CGFloat {
        let frames = pageKinds.compactMap { tabFrames[tabID($0)] }
        guard frames.count == pageKinds.count, !frames.isEmpty else { return CGFloat(selectedPageIndex) }
        if centerX <= frames[0].midX { return 0 }
        for index in 0..<(frames.count - 1) where centerX <= frames[index + 1].midX {
            let start = frames[index].midX
            let end = frames[index + 1].midX
            let fraction = end > start ? (centerX - start) / (end - start) : 0
            return CGFloat(index) + fraction
        }
        return CGFloat(frames.count - 1)
    }

    private var header: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 2) {
                    tab("汇总", kind: nil)
                    ForEach(visibleKinds) { kind in
                        tab(kind.name, kind: kind)
                    }
                }
                .padding(3)
                .background(alignment: .topLeading) {
                    if let frame = selectionFrame {
                        Capsule()
                            .fill(.clear)
                            .frame(width: frame.width, height: frame.height)
                            .glassEffect(.regular.tint(.accentColor.opacity(0.18)), in: .capsule)
                            .scaleEffect(!reduceMotion && isDraggingProvider ? 1.05 : 1)
                            .animation(reduceMotion ? nil : AppMotion.press, value: isDraggingProvider)
                            .offset(x: frame.minX, y: frame.minY)
                            .allowsHitTesting(false)
                    }
                }
                .glassEffect(.regular, in: .capsule)
                .coordinateSpace(name: "provider-switcher")
                .onPreferenceChange(ProviderTabFrames.self) { tabFrames = $0 }
                .contentShape(.capsule)
                .simultaneousGesture(providerDragGesture)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("厂商导航")

                Spacer(minLength: 0)
                panelActions
            }
        }
    }

    private func tab(_ title: String, kind: ProviderKind?) -> some View {
        let selected = highlightedKind == kind
        return Button {
            select(kind)
        } label: {
            HStack(spacing: 5) {
                if let kind {
                    ProviderLogo(kind: kind)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, 8)
            .frame(minHeight: 30)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Capsule())
        }
        .buttonStyle(AppPressButtonStyle())
        .background {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: ProviderTabFrames.self,
                    value: [tabID(kind): geometry.frame(in: .named("provider-switcher"))]
                )
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var overview: some View {
        VStack(spacing: 10) {
            TokenSummaryCard(kinds: visibleKinds, states: store.states)

            VStack(alignment: .leading, spacing: 6) {
                Text("厂商用量").font(.headline)
                ForEach(visibleKinds) { kind in
                    Button {
                        select(kind)
                    } label: {
                        HStack(spacing: 10) {
                            ProviderLogo(kind: kind)
                                .scaleEffect(!reduceMotion && hoveredKind == kind ? 1.06 : 1)
                            Text(kind.name)
                                .font(.callout.weight(.medium))
                            Spacer()
                            providerStatus(kind)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .offset(x: reduceMotion || hoveredKind != kind ? 0 : 3)
                        }
                        .frame(minHeight: 32)
                        .padding(.horizontal, 8)
                        .background(
                            hoveredKind == kind ? Color.primary.opacity(0.055) : .clear,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(AppPressButtonStyle())
                    .onHover { hovering in
                        hoveredKind = hovering ? kind : nil
                    }
                    if kind != visibleKinds.last { Divider() }
                }
            }
            .dashboardCard()
            .animation(reduceMotion ? nil : AppMotion.hover, value: hoveredKind)
        }
    }

    @ViewBuilder
    private func providerStatus(_ kind: ProviderKind) -> some View {
        switch store.states[kind] {
        case .ready(let snapshot):
            if !snapshot.windows.isEmpty {
                let preferred = snapshot.windows.filter { $0.title == "5 小时" || $0.title == "周限额" }
                let windows = preferred.isEmpty ? snapshot.windows : preferred
                HStack(spacing: 10) {
                    ForEach(windows.prefix(2)) { window in
                        QuotaRow(window: window, tint: kind.tint, compact: true)
                    }
                }
                .frame(width: 214)
            } else if let balance = snapshot.balances.first(where: { $0.label == "API 余额" }) {
                Text(balanceText(balance)).monospacedDigit()
            } else {
                Text(snapshot.plan ?? "已连接")
            }
        case .unavailable: Text("暂不可用")
        case .notDetected: Text("未连接")
        case .loading, .none: Text("正在检测")
        }
    }

    @ViewBuilder
    private func providerContent(_ kind: ProviderKind) -> some View {
        switch store.states[kind] {
        case .ready(let snapshot):
            let isDeepSeekAPI = kind == .deepSeek && snapshot.planTier == .api
            pairedCards(main: {
                if !snapshot.windows.isEmpty {
                    QuotaCard(snapshot: snapshot,
                              totals: tokenDeltas(kinds: [kind], states: store.states),
                              minimumHeight: providerCardHeight)
                } else {
                    TokenSummaryCard(
                        kinds: [kind],
                        states: store.states,
                        wallet: isDeepSeekAPI ? displayBalances(
                            kind: kind, snapshot: snapshot, includeRecentConsumption: true, separator: "\n"
                        ) : nil,
                        providerCardHeight: providerCardHeight
                    )
                }
            }, side: { AccountCard(snapshot: snapshot, minimumHeight: providerCardHeight) })

            if let message = snapshot.message {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .dashboardCard()
            }
            let daily = snapshot.dailyTokens ?? []
            let hasDailyUsage = daily.contains { $0.tokens > 0 }
            if isDeepSeekAPI || (!snapshot.windows.isEmpty && hasDailyUsage) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("近 30 天 Token 用量").font(.headline)
                    Group {
                        if hasDailyUsage {
                            TokenSparkline(daily: daily)
                        } else {
                            Text("暂无 Token 记录")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(height: 36)
                }
                .dashboardCard()
            }
        case .unavailable(let message):
            Label(message, systemImage: "exclamationmark.circle")
                .foregroundStyle(.secondary)
                .dashboardCard()
        case .loading, .none:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在检测 \(kind.name)…").foregroundStyle(.secondary)
            }
            .dashboardCard()
        case .notDetected:
            EmptyView()
        }
    }

    private func pairedCards<Main: View, Side: View>(
        @ViewBuilder main: () -> Main,
        @ViewBuilder side: () -> Side
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            main().frame(maxWidth: .infinity)
            side().frame(width: 140)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func activity(kinds: [ProviderKind]) -> some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Token 活动").font(.headline)
                    Spacer()
                    Picker("统计口径", selection: $period) {
                        ForEach(TrendPeriod.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .animation(reduceMotion ? nil : AppMotion.selection, value: period)
                }

                TrendChartPager(
                    kinds: kinds,
                    snapshot: { store.states[$0]?.snapshot },
                    chartHeight: 118 + max(0, geometry.size.height - Self.activityHeight),
                    period: $period,
                    reloadToken: store.lastRefreshedAt
                )
            }
            .dashboardCard(minimumHeight: geometry.size.height)
        }
    }

    private var panelActions: some View {
        HStack(spacing: 6) {
            Button {
                Task { await store.refresh(force: true) }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
                    .symbolEffect(.rotate, isActive: store.isRefreshing && !reduceMotion)
            }
            .help("刷新")
            .disabled(store.isRefreshing)

            Button {
                setSettings(true)
            } label: {
                Label("设置", systemImage: "gearshape")
                    .labelStyle(.iconOnly)
            }
            .help("设置")
            .keyboardShortcut(",", modifiers: .command)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .fixedSize()
    }
}

private struct ProviderPageLayout: Layout {
    let viewportHeight: CGFloat
    let minimumActivityHeight: CGFloat
    private let spacing: CGFloat = 10

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let topHeight = subviews[0].sizeThatFits(.init(width: width, height: nil)).height
        return CGSize(width: width, height: max(viewportHeight, topHeight + spacing + minimumActivityHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let topProposal = ProposedViewSize(width: bounds.width, height: nil)
        let topHeight = subviews[0].sizeThatFits(topProposal).height
        subviews[0].place(at: bounds.origin, anchor: .topLeading, proposal: topProposal)
        subviews[1].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + topHeight + spacing),
            anchor: .topLeading,
            proposal: .init(width: bounds.width, height: bounds.height - topHeight - spacing)
        )
    }
}

private struct ProviderCardHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private extension View {
    func dashboardCard(minimumHeight: CGFloat? = nil, measureProviderCard: Bool = false) -> some View {
        padding(12)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: measureProviderCard)
            .background {
                if measureProviderCard {
                    GeometryReader { geometry in
                        Color.clear.preference(key: ProviderCardHeight.self, value: geometry.size.height)
                    }
                }
            }
            .frame(minHeight: minimumHeight, alignment: .topLeading)
            .background(.background.secondary, in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(.separator.opacity(0.55))
                    .allowsHitTesting(false)
            }
    }
}

private struct ProviderLogo: View {
    let kind: ProviderKind
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let suffix = colorScheme == .dark ? "dark" : "light"
        Group {
            if let url = Bundle.module.url(forResource: "\(kind.rawValue)-\(suffix)",
                                            withExtension: "png", subdirectory: "Brands"),
               let image = NSImage(contentsOf: url) {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "app")
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}

private struct QuotaCard: View {
    let snapshot: ProviderSnapshot
    let totals: (today: Int, week: Int, month: Int, all: Int)?
    let minimumHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("限额").font(.headline)
            ForEach(snapshot.windows) { window in
                QuotaRow(window: window, tint: snapshot.kind.tint)
            }

            if let totals {
                Divider()
                Text("Token 用量").font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 8) {
                    tokenStat("今日", totals.today)
                    tokenStat("本周", totals.week)
                    tokenStat("本月", totals.month)
                    tokenStat("累计", totals.all)
                }
            }
        }
        .dashboardCard(minimumHeight: minimumHeight, measureProviderCard: true)
    }
}

private struct AccountCard: View {
    let snapshot: ProviderSnapshot
    let minimumHeight: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("账户").font(.headline)
            Text(snapshot.plan ?? "已连接")
                .font(.title3.weight(.semibold))
                .lineLimit(2)
            if let account = snapshot.account {
                Text(account)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(account)
            }
            if snapshot.kind == .codex || snapshot.kind == .kimi {
                Divider()
                if snapshot.kind == .kimi {
                    accountValue("加油包余额", kimiWallet)
                } else if snapshot.planTier != .api {
                    accountValue("积分余额", codexCredits)
                    accountValue("额度重置卡", snapshot.codexResetCount.map { "\($0.formatted()) 次" })
                }
                accountValue("API 余额", snapshot.balances.first { $0.label == "API 余额" }.map(balanceText))
            } else if snapshot.kind == .deepSeek && snapshot.planTier == .api {
                if let requests = snapshot.requestCount {
                    Divider()
                    accountValue("30 天请求", requests.formatted())
                }
            } else {
                ForEach(displayBalances(kind: snapshot.kind, snapshot: snapshot), id: \.label) { balance in
                    metric(balance.label, balance.text)
                }
            }
            if let url = snapshot.kind.website {
                Link(destination: url) {
                    Label(snapshot.planTier == .api ? "用量控制台" : "账户页", systemImage: "arrow.up.right")
                }
                .font(.caption)
            }
        }
        .dashboardCard(minimumHeight: minimumHeight, measureProviderCard: true)
    }

    private var kimiWallet: String? {
        let balance = snapshot.balances.first { $0.label == "加油包" }
            ?? snapshot.balances.first { $0.label == "Extra Usage" }
        return balance.map(balanceText)
    }

    private var codexCredits: String? {
        switch snapshot.codexCreditBalance {
        case .limited(let balance): balance.formatted(.number.precision(.fractionLength(0...2)))
        case .unlimited: "不限"
        case nil: nil
        }
    }

    private func accountValue(_ title: String, _ value: String?) -> some View {
        LabeledContent {
            Text(value ?? "未获取")
                .fontWeight(value == nil ? .regular : .semibold)
                .monospacedDigit()
                .foregroundStyle(value == nil ? .secondary : .primary)
        } label: {
            Text(title).foregroundStyle(.secondary)
        }
        .font(.caption)
    }
}

@MainActor
private func balanceMetrics(_ values: [(label: String, text: String)]) -> some View {
    HStack(alignment: .top, spacing: 12) {
        ForEach(values, id: \.label) { value in
            VStack(alignment: .leading, spacing: 4) {
                Text(value.label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(value.text)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
        }
    }
}

private struct TokenSummaryCard: View {
    let kinds: [ProviderKind]
    let states: [ProviderKind: ProviderState]
    var wallet: [(label: String, text: String)]? = nil
    var providerCardHeight: CGFloat? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let wallet {
                Text("API 钱包").font(.headline)
                if wallet.isEmpty {
                    Text("暂无余额数据").font(.caption).foregroundStyle(.secondary)
                } else {
                    let balances = wallet.filter { !$0.label.contains("消费") }
                    let spending = wallet.filter { $0.label.contains("消费") }
                    if !balances.isEmpty { balanceMetrics(balances) }
                    if !spending.isEmpty { balanceMetrics(spending) }
                }
                Divider()
            }
            Text("Token 用量").font(wallet == nil ? .headline : .caption)
                .foregroundStyle(wallet == nil ? .primary : .secondary)
            if let totals = tokenDeltas(kinds: kinds, states: states) {
                HStack(spacing: 12) {
                    tokenStat("今日", totals.today)
                    tokenStat("本周", totals.week)
                    tokenStat("本月", totals.month)
                    tokenStat("累计", totals.all)
                }
            } else {
                Text("暂无 Token 记录").font(.callout).foregroundStyle(.secondary)
            }
        }
        .dashboardCard(minimumHeight: providerCardHeight, measureProviderCard: providerCardHeight != nil)
    }
}

private struct TokenSparkline: View {
    let daily: [DailyTokenUsage]

    var body: some View {
        Chart(Array(daily.suffix(30)), id: \.day) { point in
            BarMark(x: .value("日期", point.day, unit: .day), y: .value("Token", point.tokens))
                .cornerRadius(2)
                .foregroundStyle(.secondary)
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .accessibilityLabel("近 30 天 Token 用量")
    }
}

@MainActor
private func tokenStat(_ title: String, _ value: Int) -> some View {
    metric(title, value.formatted(.number.notation(.compactName)))
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityValue(value.formatted() + " Token")
}

@MainActor
private func metric(_ title: String, _ value: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
        Text(title)
            .font(.caption)
            .foregroundStyle(.secondary)
        AnimatedMetricText(value)
    }
    .accessibilityElement(children: .combine)
}

private struct AnimatedMetricText: View {
    let value: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ value: String) {
        self.value = value
    }

    var body: some View {
        Text(value)
            .font(.title3.weight(.semibold))
            .monospacedDigit()
            .lineLimit(2)
            .minimumScaleFactor(0.8)
            .contentTransition(reduceMotion ? .identity : .numericText())
            .animation(reduceMotion ? nil : AppMotion.value, value: value)
    }
}

private struct SettingsView: View {
    @ObservedObject var store: QuotaStore
    let onDone: () -> Void
    @State private var launchAtLogin = false
    @State private var launchError: String?
    @AppStorage(QuotaStore.refreshIntervalKey) private var refreshMinutes = 5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button(action: onDone) {
                    Label("返回", systemImage: "chevron.left")
                        .labelStyle(.iconOnly)
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .help("返回")
                .keyboardShortcut(.cancelAction)

                Text("设置")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }

            Form {
                Section("通用") {
                    Toggle(isOn: Binding(get: { launchAtLogin }, set: updateLaunchAtLogin)) {
                        Label("开机启动", systemImage: "power")
                    }
                    .toggleStyle(.switch)

                    if let launchError {
                        Label(launchError, systemImage: "exclamationmark.circle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .transition(reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity))
                    }

                    Picker(selection: $refreshMinutes) {
                        Text("1 分钟").tag(1)
                        Text("5 分钟").tag(5)
                        Text("10 分钟").tag(10)
                    } label: {
                        Label("刷新频率", systemImage: "arrow.clockwise")
                    }
                    .pickerStyle(.menu)
                    .onChange(of: refreshMinutes) { _, newValue in
                        store.updateRefreshInterval(minutes: newValue)
                    }
                }

                Section {
                    LabeledContent {
                        Label {
                            Text(deepSeekStatus.text)
                                .foregroundStyle(.secondary)
                        } icon: {
                            Circle()
                                .fill(deepSeekStatus.color)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                    } label: {
                        Label("DeepSeek 登录", systemImage: "key")
                    }
                } header: {
                    Text("账户")
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 0, for: .scrollContent)
        }
        .animation(reduceMotion ? nil : AppMotion.content, value: launchError)
        .onAppear {
            updateLaunchStatus()
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            updateLaunchStatus()
        } catch {
            launchError = "无法更改开机启动设置。"
        }
    }

    private func updateLaunchStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        launchError = status == .requiresApproval
            ? "请在系统设置的「登录项与扩展」中批准 Quota Bar。"
            : nil
    }

    private var deepSeekStatus: (text: String, color: Color) {
        switch store.states[.deepSeek] {
        case .ready(let snapshot):
            return snapshot.tokenUsage != nil || snapshot.requestCount != nil
                ? ("已登录，用量统计开启", .green)
                : ("已连接", .green)
        case .notDetected:
            return ("未检测到 DSH 登录", Color.secondary)
        case .unavailable:
            return ("登录已失效或不可用", .orange)
        case .loading, .none:
            return ("检测中…", Color.secondary)
        }
    }
}
