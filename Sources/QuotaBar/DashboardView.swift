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

private struct HeaderHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PageTopHeights: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]

    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue()) { _, new in new }
    }
}

struct DashboardView: View {
    static let panelSize = CGSize(width: 468, height: 624)
    static let settingsSize = CGSize(width: panelSize.width, height: 368)
    private static let activityHeight: CGFloat = 202
    nonisolated static let notchMinimumHeight: CGFloat = 362
    private static let initialNotchSettingsHeight: CGFloat = 652

    nonisolated static func notchWidth(providerCount: Int) -> CGFloat {
        CGFloat(760 + min(max(providerCount - 1, 0), 5) * 30)
    }
    private static let panelInset: CGFloat = 16

    @ObservedObject var store: QuotaStore
    private let horizontal: Bool
    private let notchInset: CGFloat
    private let onClose: (() -> Void)?
    private let onResize: (CGSize) -> Void
    @State private var selection: ProviderKind?
    @State private var period: TrendPeriod = .all
    @State private var showSettings = false
    @State private var measuredSettingsHeight: CGFloat?
    @State private var hoveredKind: ProviderKind?
    @State private var tabFrames: [String: CGRect] = [:]
    @State private var dragPagePosition: CGFloat?
    @GestureState private var isDraggingProvider = false
    @State private var providerCardHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 48
    @State private var pageTopHeights: [String: CGFloat] = [:]
    @State private var lastReportedSize = DashboardView.panelSize
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        store: QuotaStore,
        initialSelection: ProviderKind? = nil,
        initialPeriod: TrendPeriod = .all,
        initialShowSettings: Bool = false,
        horizontal: Bool = false,
        notchInset: CGFloat = 0,
        onClose: (() -> Void)? = nil,
        onResize: @escaping (CGSize) -> Void = { _ in }
    ) {
        self.store = store
        self.horizontal = horizontal
        self.notchInset = notchInset
        self.onClose = onClose
        self.onResize = onResize
        _selection = State(initialValue: initialSelection)
        _period = State(initialValue: initialPeriod)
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

    /// 当前选中页面的自适应总高度：至少保持 panelSize.height，内容超出时自动增高至完整展示，
    /// 最高不超过当前屏幕可见高度（保留安全边距，超出时才退回 ScrollView 滚动）。
    private var notchSettingsHeight: CGFloat { measuredSettingsHeight ?? Self.initialNotchSettingsHeight }

    private var adaptivePanelHeight: CGFloat {
        if horizontal {
            let cards = pageTopHeights[tabID(selectedKind)] ?? 0
            return max(Self.notchMinimumHeight, ceil(cards + max(30, notchInset) + 20))
        }
        guard let topHeight = pageTopHeights[tabID(selectedKind)], topHeight > 0 else {
            return Self.panelSize.height
        }
        let requiredContentHeight = topHeight + 10 + Self.activityHeight + 2
        let chromeHeight = (headerHeight > 0 ? headerHeight : 48) + Self.panelInset * 2
        let screenLimit = (NSScreen.main?.visibleFrame.height ?? 900) - 48
        return min(max(Self.panelSize.height, ceil(requiredContentHeight + chromeHeight)), max(Self.panelSize.height, screenLimit))
    }

    private func syncPanelHeightIfNeeded() {
        guard !showSettings, horizontal || onClose == nil else { return }
        reportSize(height: adaptivePanelHeight)
    }

    private func reportSize(height: CGFloat) {
        let width = horizontal ? Self.notchWidth(providerCount: visibleKinds.count) : Self.panelSize.width
        let size = CGSize(width: width, height: height)
        guard abs(size.width - lastReportedSize.width) > 1 || abs(size.height - lastReportedSize.height) > 1 else { return }
        lastReportedSize = size
        onResize(size)
    }

    var body: some View {
        VStack(spacing: 0) {
            if horizontal {
                HStack {
                    if showSettings {
                        SettingsHeading(onBack: { setSettings(false) })
                            .controlSize(.small)
                    }
                    Spacer(minLength: 0)
                    panelActions.controlSize(.small)
                }
                .frame(height: max(30, notchInset), alignment: .center)
                .padding(.bottom, 8)
            }

            ZStack {
                if showSettings {
                    SettingsView(store: store, onDone: { setSettings(false) },
                                 onClose: horizontal ? nil : onClose, showsHeading: !horizontal,
                                 onContentHeight: { contentHeight in
                                     guard horizontal, showSettings else { return }
                                     measuredSettingsHeight = max(360, ceil(contentHeight + max(30, notchInset) + 20))
                                     reportSize(height: notchSettingsHeight)
                                 })
                        .transition(reduceMotion ? .identity : .move(edge: horizontal ? .bottom : .trailing).combined(with: .opacity))
                } else if horizontal {
                    HStack(alignment: .top, spacing: 10) {
                        GlassEffectContainer(spacing: 0) { providerSwitcher }
                        providerPager
                    }
                    .transition(reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity))
                } else {
                    VStack(spacing: 0) {
                        header
                            .padding(.bottom, 12)
                            .background {
                                GeometryReader { geometry in
                                    Color.clear.preference(key: HeaderHeight.self, value: geometry.size.height)
                                }
                            }
                        providerPager
                    }
                    .transition(reduceMotion ? .identity : .move(edge: .leading).combined(with: .opacity))
                }
            }
            .clipped()
        }
        .padding(.horizontal, Self.panelInset)
        .padding(.top, horizontal ? 0 : Self.panelInset)
        .padding(.bottom, horizontal ? 12 : Self.panelInset)
        .environment(\.locale, appLanguage.locale)
        .animation(reduceMotion ? nil : AppMotion.page, value: showSettings)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await store.refresh() }
        .onAppear {
            if horizontal { syncPanelHeightIfNeeded() }
        }
        .onChange(of: visibleKinds) { _, kinds in
            dragPagePosition = nil
            if let selection, !kinds.contains(selection) { self.selection = nil }
            if horizontal {
                reportSize(height: showSettings ? notchSettingsHeight : adaptivePanelHeight)
            }
        }
        .onChange(of: isDraggingProvider) { _, dragging in
            if !dragging, dragPagePosition != nil { select(selectedKind) }
        }
        .onChange(of: selectedKind) { _, _ in
            syncPanelHeightIfNeeded()
        }
        .onPreferenceChange(ProviderCardHeight.self) { providerCardHeight = ceil($0) }
        .onPreferenceChange(HeaderHeight.self) { value in
            if value > 0 { headerHeight = ceil(value) }
            syncPanelHeightIfNeeded()
        }
        .onPreferenceChange(PageTopHeights.self) { heights in
            pageTopHeights = heights
            syncPanelHeightIfNeeded()
        }
    }

    private func setSettings(_ presented: Bool) {
        withAnimation(reduceMotion ? nil : AppMotion.page) {
            showSettings = presented
            guard horizontal || onClose == nil else { return }
            if presented {
                if horizontal { reportSize(height: notchSettingsHeight) } else { onResize(Self.settingsSize) }
            } else {
                // The menu popover uses a separate size for the settings view.
                if !horizontal { lastReportedSize = Self.settingsSize }
                reportSize(height: adaptivePanelHeight)
            }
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
                    let offset = reduceMotion ? 0 : min(max(distance, -1), 1) * 0.16
                    providerPage(kind, viewport: size)
                        .frame(width: size.width, height: size.height)
                        .scaleEffect(reduceMotion ? 1 : 0.985 + 0.015 * visibility)
                        .offset(x: horizontal ? 0 : offset * size.width,
                                y: horizontal ? offset * size.height : 0)
                        .opacity(visibility)
                        .allowsHitTesting(kind == selectedKind && dragPagePosition == nil)
                        .accessibilityHidden(kind != selectedKind)
                }
            }
            .clipped()
        }
    }

    @ViewBuilder
    private func providerPage(_ kind: ProviderKind?, viewport: CGSize) -> some View {
        if horizontal && viewport.width >= 450 && !visibleKinds.isEmpty {
            HStack(alignment: .top, spacing: 12) {
                pageCards(kind)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(key: PageTopHeights.self, value: [tabID(kind): geometry.size.height])
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                activity(kinds: kind.map { [$0] } ?? visibleKinds, compact: true)
                    .frame(width: min(430, viewport.width * 0.42))
            }
        } else if horizontal {
            noProviders.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            verticalProviderPage(kind, viewportHeight: viewport.height)
        }
    }

    private var noProviders: some View {
        ContentUnavailableView(
            L10n.text("未发现可用厂商", "No Providers Detected", lang: appLanguage),
            systemImage: "chart.bar.xaxis",
            description: Text(L10n.text(
                "登录 Codex、Kimi Code 或 DeepSeek Harness。",
                "Sign in to Codex, Kimi Code, or DeepSeek Harness.",
                lang: appLanguage
            ))
        )
    }

    private func pageCards(_ kind: ProviderKind?) -> some View {
        VStack(spacing: 10) {
            if let kind { providerContent(kind) } else { overview }
        }
    }

    private func verticalProviderPage(_ kind: ProviderKind?, viewportHeight: CGFloat) -> some View {
        ScrollView {
            if visibleKinds.isEmpty {
                noProviders.frame(minHeight: viewportHeight)
            } else {
                ProviderPageLayout(viewportHeight: viewportHeight, minimumActivityHeight: Self.activityHeight) {
                    pageCards(kind)
                    .background {
                        GeometryReader { geometry in
                            Color.clear.preference(
                                key: PageTopHeights.self,
                                value: [tabID(kind): geometry.size.height]
                            )
                        }
                    }
                    activity(kinds: kind.map { [$0] } ?? visibleKinds)
                }
            }
        }
        .scrollIndicators(.never, axes: .vertical)
        .scrollEdgeEffectHidden(true, for: [.top, .bottom])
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
        let center = selectedFrame.contains(drag.startLocation)
            ? tabCenter(selectedFrame) + (horizontal ? drag.translation.height : drag.translation.width)
            : (horizontal ? drag.location.y : drag.location.x)
        return pagePosition(forCenter: center)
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

    private func tabCenter(_ frame: CGRect) -> CGFloat {
        horizontal ? frame.midY : frame.midX
    }

    private func pagePosition(forCenter center: CGFloat) -> CGFloat {
        let centers = pageKinds.compactMap { tabFrames[tabID($0)].map(tabCenter) }
        guard centers.count == pageKinds.count, let first = centers.first else { return CGFloat(selectedPageIndex) }
        if center <= first { return 0 }
        for index in 0..<(centers.count - 1) where center <= centers[index + 1] {
            let start = centers[index]
            let end = centers[index + 1]
            let fraction = end > start ? (center - start) / (end - start) : 0
            return CGFloat(index) + fraction
        }
        return CGFloat(centers.count - 1)
    }

    private var header: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 8) {
                providerSwitcher
                Spacer(minLength: 0)
                panelActions
            }
        }
    }

    private var providerSwitcher: some View {
        let layout = horizontal ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 2))
        let outline = horizontal ? AnyShape(RoundedRectangle(cornerRadius: 15)) : AnyShape(Capsule())
        return layout {
            tab(L10n.text("汇总", "Summary", lang: appLanguage), kind: nil)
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
        .glassEffect(.regular, in: outline)
        .coordinateSpace(name: "provider-switcher")
        .onPreferenceChange(ProviderTabFrames.self) { tabFrames = $0 }
        .contentShape(outline)
        .simultaneousGesture(providerDragGesture)
        .animation(reduceMotion ? nil : AppMotion.selection, value: highlightedKind)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.text("厂商导航", "Providers", lang: appLanguage))
    }

    private func tab(_ title: String, kind: ProviderKind?) -> some View {
        let selected = highlightedKind == kind
        let showTitle = !horizontal && (kind == nil || selected)
        return Button {
            select(kind)
        } label: {
            HStack(spacing: 5) {
                if let kind {
                    ProviderLogo(kind: kind)
                        .opacity(selected ? 1 : 0.72)
                } else if horizontal {
                    Image(systemName: "square.grid.2x2")
                        .frame(width: 16, height: 16)
                }
                if showTitle {
                    Text(title)
                        .lineLimit(1)
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.92, anchor: .leading)))
                }
            }
            .font((horizontal ? Font.caption : .callout).weight(.medium))
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, horizontal ? 0 : (showTitle ? 9 : 7))
            .frame(width: horizontal ? 34 : nil)
            .frame(minHeight: horizontal ? 27 : 30)
            .fixedSize(horizontal: !horizontal, vertical: false)
            .contentShape(Capsule())
        }
        .buttonStyle(AppPressButtonStyle())
        .help(title)
        .accessibilityLabel(title)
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
            if !horizontal { TokenSummaryCard(kinds: visibleKinds, states: store.states) }

            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.text("厂商用量", "Providers", lang: appLanguage)).font(.headline)
                ForEach(visibleKinds) { kind in
                    Button {
                        select(kind)
                    } label: {
                        HStack(spacing: 10) {
                            ProviderLogo(kind: kind)
                                .scaleEffect(!reduceMotion && hoveredKind == kind ? 1.06 : 1)
                            if !horizontal {
                                Text(kind.name)
                                    .font(.callout.weight(.medium))
                                Spacer()
                            }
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
                    .accessibilityLabel(kind.name)
                    .help(kind.name)
                    .onHover { hovering in
                        hoveredKind = hovering ? kind : nil
                    }
                    if kind != visibleKinds.last { Divider() }
                }
            }
            .dashboardCard()
            .animation(reduceMotion ? nil : AppMotion.hover, value: hoveredKind)

            if horizontal { TokenSummaryCard(kinds: visibleKinds, states: store.states) }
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
                .frame(width: horizontal ? nil : 214)
                .frame(maxWidth: horizontal ? .infinity : nil)
            } else if let balance = snapshot.balances.first(where: { $0.label == "API 余额" }) {
                Text(balanceText(balance)).monospacedDigit()
            } else {
                Text(snapshot.plan ?? L10n.text("已连接", "Connected", lang: appLanguage))
            }
        case .unavailable: Text(L10n.text("暂不可用", "Unavailable", lang: appLanguage))
        case .notDetected: Text(L10n.text("未连接", "Not Connected", lang: appLanguage))
        case .loading, .none: Text(L10n.text("正在检测", "Checking", lang: appLanguage))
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
            } else if snapshot.windows.isEmpty && kind == .claude {
                QuotaSetupHintCard(kind: kind)
            }
            let daily = snapshot.dailyTokens ?? []
            let hasDailyUsage = daily.contains { $0.tokens > 0 }
            if isDeepSeekAPI || (!snapshot.windows.isEmpty && hasDailyUsage) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(L10n.text("近 30 天 Token 用量", "Last 30 Days Tokens", lang: appLanguage)).font(.headline)
                    Group {
                        if hasDailyUsage {
                            TokenSparkline(daily: daily)
                        } else {
                            Text(L10n.text("暂无 Token 记录", "No token records", lang: appLanguage))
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
                Text(L10n.text("正在检测 \(kind.name)…", "Checking \(kind.name)…", lang: appLanguage))
                    .foregroundStyle(.secondary)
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
            side().frame(width: horizontal ? 105 : 140)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func activity(kinds: [ProviderKind], compact: Bool = false) -> some View {
        GeometryReader { geometry in
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(L10n.text("Token 活动", "Token Activity", lang: appLanguage)).font(.headline)
                    Spacer()
                    if compact {
                        periodPicker.pickerStyle(.menu).fixedSize()
                    } else {
                        periodPicker.pickerStyle(.segmented)
                    }
                }

                TrendChartPager(
                    kinds: kinds,
                    snapshot: { store.states[$0]?.snapshot },
                    chartHeight: compact ? max(44, geometry.size.height - 92)
                        : 118 + max(0, geometry.size.height - Self.activityHeight),
                    period: $period,
                    reloadToken: store.lastRefreshedAt,
                    fitAllHistory: compact
                )
            }
            .dashboardCard(minimumHeight: geometry.size.height)
        }
    }

    private var periodPicker: some View {
        Picker(L10n.text("统计口径", "Period", lang: appLanguage), selection: $period) {
            ForEach(TrendPeriod.allCases) { item in
                Text(L10n.periodTitle(item, lang: appLanguage)).tag(item)
            }
        }
        .labelsHidden()
        .animation(reduceMotion ? nil : AppMotion.selection, value: period)
    }

    private var panelActions: some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(reduceMotion ? nil : AppMotion.selection) {
                    appLanguage = appLanguage.toggled
                }
            } label: {
                Text(appLanguage.toggleLabel)
                    .font(.caption.weight(.semibold))
                    .frame(minWidth: 20, minHeight: 16)
            }
            .help(L10n.switchLanguageHelp(appLanguage))
            .accessibilityLabel(L10n.switchLanguageHelp(appLanguage))

            Button {
                Task { await store.refresh(force: true) }
            } label: {
                Label(L10n.text("刷新", "Refresh", lang: appLanguage), systemImage: "arrow.clockwise")
                    .labelStyle(.iconOnly)
                    .symbolEffect(.rotate, isActive: store.isRefreshing && !reduceMotion)
            }
            .help(L10n.text("刷新", "Refresh", lang: appLanguage))
            .disabled(store.isRefreshing)

            Button {
                setSettings(horizontal ? !showSettings : true)
            } label: {
                Label(L10n.text("设置", "Settings", lang: appLanguage), systemImage: "gearshape")
                    .labelStyle(.iconOnly)
            }
            .help(L10n.text("设置", "Settings", lang: appLanguage))
            .keyboardShortcut(",", modifiers: .command)
            if let onClose { ClosePanelButton(action: onClose) }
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
    private let edgeInset: CGFloat = 1

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        let topHeight = subviews[0].sizeThatFits(.init(width: width, height: nil)).height
        return CGSize(width: width, height: max(viewportHeight, topHeight + spacing + minimumActivityHeight + edgeInset * 2))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let topProposal = ProposedViewSize(width: bounds.width, height: nil)
        let topHeight = subviews[0].sizeThatFits(topProposal).height
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + edgeInset),
            anchor: .topLeading,
            proposal: topProposal
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX, y: bounds.minY + edgeInset + topHeight + spacing),
            anchor: .topLeading,
            proposal: .init(width: bounds.width, height: max(0, bounds.height - edgeInset * 2 - topHeight - spacing))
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
        let cardShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return padding(12)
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
            .background(.background.secondary, in: cardShape)
            .overlay {
                cardShape
                    .strokeBorder(.separator.opacity(0.5), lineWidth: 1)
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

/// 当 Claude Code 或 Gemini 仅读取到本地日志、尚未检测到终端 CLI 的 OAuth 凭据时，
/// 首次切到对应厂商页展示一次性引导提示卡片（支持一键复制终端登录命令与「不再提示」）。
private struct QuotaSetupHintCard: View {
    let kind: ProviderKind
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh
    @AppStorage("dismissedClaudeQuotaHint") private var dismissedClaude = false
    @AppStorage("dismissedGeminiQuotaHint") private var dismissedGemini = false
    @State private var copied = false

    private var isDismissed: Bool {
        kind == .claude ? dismissedClaude : dismissedGemini
    }

    private var command: String {
        kind == .claude ? "claude auth login" : "gemini"
    }

    var body: some View {
        if !isDismissed {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "lightbulb")
                        .foregroundStyle(kind.tint)
                    Text(title)
                        .font(.callout.weight(.semibold))
                    Spacer()
                }
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(command, forType: .string)
                        copied = true
                        Task {
                            try? await Task.sleep(for: .seconds(1.8))
                            copied = false
                        }
                    } label: {
                        Label(
                            copied
                                ? L10n.text("已复制 \(command)", "Copied \(command)", lang: appLanguage)
                                : L10n.text("复制 \(command)", "Copy \(command)", lang: appLanguage),
                            systemImage: copied ? "checkmark" : "doc.on.doc"
                        )
                        .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Spacer()

                    Button(L10n.text("我知道了", "Got it", lang: appLanguage)) {
                        if kind == .claude { dismissedClaude = true }
                        else { dismissedGemini = true }
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .dashboardCard()
        }
    }

    private var title: String {
        if kind == .claude {
            return L10n.text("如何显示 5 小时 / 周限额？", "How to show 5h & weekly quotas?", lang: appLanguage)
        }
        return L10n.text("如何显示 Gemini 模型配额？", "How to show Gemini model quotas?", lang: appLanguage)
    }

    private var description: String {
        if kind == .claude {
            return L10n.text(
                "当前仅检测到本地会话日志（如 Claude Desktop）。在终端运行一次 claude auth login 生成 OAuth 凭据后点击刷新，即可自动展示订阅限额与重置倒计时。",
                "Only local session logs were found (e.g. from Claude Desktop). Run claude auth login once in Terminal and refresh to display live 5h/weekly quotas.",
                lang: appLanguage
            )
        }
        return L10n.text(
            "当前正在统计本地 Token 用量。在终端运行 gemini 并执行 /auth 选择「Login with Google」（API Key 模式无配额接口），刷新后即可显示各模型配额条。",
            "Currently tracking local token usage. Run gemini in Terminal and use /auth → Login with Google (API Key mode has no quota endpoint), then refresh to show per-model quotas.",
            lang: appLanguage
        )
    }
}

private struct QuotaCard: View {
    let snapshot: ProviderSnapshot
    let totals: (today: Int, week: Int, month: Int, all: Int)?
    let minimumHeight: CGFloat
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(L10n.text("限额", "Quotas", lang: appLanguage)).font(.headline)
            ForEach(snapshot.windows) { window in
                QuotaRow(window: window, tint: snapshot.kind.tint)
            }

            if let totals {
                Divider()
                Text(L10n.text("Token 用量", "Token Usage", lang: appLanguage)).font(.caption).foregroundStyle(.secondary)
                HStack(alignment: .top, spacing: 8) {
                    tokenStat(L10n.text("今日", "Today", lang: appLanguage), totals.today)
                    tokenStat(L10n.text("本周", "Week", lang: appLanguage), totals.week)
                    tokenStat(L10n.text("本月", "Month", lang: appLanguage), totals.month)
                    tokenStat(L10n.text("累计", "All", lang: appLanguage), totals.all)
                }
            }
        }
        .dashboardCard(minimumHeight: minimumHeight, measureProviderCard: true)
    }
}

private struct AccountCard: View {
    let snapshot: ProviderSnapshot
    let minimumHeight: CGFloat
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("账户", "Account", lang: appLanguage)).font(.headline)
            Text(snapshot.plan ?? L10n.text("已连接", "Connected", lang: appLanguage))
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
                    accountValue(L10n.text("加油包余额", "Booster", lang: appLanguage), kimiWallet)
                } else if snapshot.planTier != .api {
                    accountValue(L10n.text("积分余额", "Credits", lang: appLanguage), codexCredits)
                    accountValue(
                        L10n.text("额度重置卡", "Reset Cards", lang: appLanguage),
                        snapshot.codexResetCount.map {
                            appLanguage == .zh ? "\($0.formatted()) 次" : $0.formatted()
                        }
                    )
                }
                accountValue(
                    L10n.text("API 余额", "API Balance", lang: appLanguage),
                    snapshot.balances.first { $0.label == "API 余额" }.map(balanceText)
                )
            } else if snapshot.kind == .deepSeek && snapshot.planTier == .api {
                if let requests = snapshot.requestCount {
                    Divider()
                    accountValue(L10n.text("30 天请求", "30d Requests", lang: appLanguage), requests.formatted())
                }
            } else {
                ForEach(displayBalances(kind: snapshot.kind, snapshot: snapshot), id: \.label) { balance in
                    metric(L10n.balanceLabel(balance.label, lang: appLanguage), balance.text)
                }
            }
            if let url = snapshot.kind.website {
                Link(destination: url) {
                    Label(
                        snapshot.planTier == .api
                            ? L10n.text("用量控制台", "Usage Console", lang: appLanguage)
                            : L10n.text("账户页", "Account", lang: appLanguage),
                        systemImage: "arrow.up.right"
                    )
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
        case .unlimited: L10n.text("不限", "Unlimited", lang: appLanguage)
        case nil: nil
        }
    }

    private func accountValue(_ title: String, _ value: String?) -> some View {
        LabeledContent {
            Text(value ?? L10n.text("未获取", "Unavailable", lang: appLanguage))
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
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let wallet {
                Text(L10n.text("API 钱包", "API Wallet", lang: appLanguage)).font(.headline)
                if wallet.isEmpty {
                    Text(L10n.text("暂无余额数据", "No balance data", lang: appLanguage))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    let balances = wallet.filter { !$0.label.contains("消费") }
                        .map { (L10n.balanceLabel($0.label, lang: appLanguage), $0.text) }
                    let spending = wallet.filter { $0.label.contains("消费") }
                        .map { (L10n.balanceLabel($0.label, lang: appLanguage), $0.text) }
                    if !balances.isEmpty { balanceMetrics(balances) }
                    if !spending.isEmpty { balanceMetrics(spending) }
                }
                Divider()
            }
            Text(L10n.text("Token 用量", "Token Usage", lang: appLanguage))
                .font(wallet == nil ? .headline : .caption)
                .foregroundStyle(wallet == nil ? .primary : .secondary)
            if let totals = tokenDeltas(kinds: kinds, states: states) {
                HStack(spacing: 12) {
                    tokenStat(L10n.text("今日", "Today", lang: appLanguage), totals.today)
                    tokenStat(L10n.text("本周", "Week", lang: appLanguage), totals.week)
                    tokenStat(L10n.text("本月", "Month", lang: appLanguage), totals.month)
                    tokenStat(L10n.text("累计", "All", lang: appLanguage), totals.all)
                }
            } else {
                Text(L10n.text("暂无 Token 记录", "No token records", lang: appLanguage))
                    .font(.callout)
                    .foregroundStyle(.secondary)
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
    metric(title, L10n.compactTokens(value))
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

private struct SettingsHeading: View {
    let onBack: () -> Void
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.zh

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Label(L10n.text("返回", "Back", lang: language), systemImage: "chevron.left")
                    .labelStyle(.iconOnly)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .help(L10n.text("返回", "Back", lang: language))

            Text(L10n.text("设置", "Settings", lang: language))
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        }
        .fixedSize()
    }
}

private struct SettingsView: View {
    @ObservedObject var store: QuotaStore
    let onDone: () -> Void
    let onClose: (() -> Void)?
    let showsHeading: Bool
    let onContentHeight: (CGFloat) -> Void
    @State private var launchAtLogin = false
    @State private var launchError: String?
    @AppStorage(QuotaStore.refreshIntervalKey) private var refreshMinutes = 5
    @AppStorage(AppLanguage.storageKey) private var appLanguage: AppLanguage = .zh
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if showsHeading {
                HStack(spacing: 10) {
                    SettingsHeading(onBack: onDone)
                    Spacer()
                    if let onClose { ClosePanelButton(action: onClose) }
                }
            }

            settingsForm {
                PanelLocationSettings()
                generalSettings
            }
            .scrollDisabled(!showsHeading)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                if !showsHeading, height > 1 { onContentHeight(height) }
            }
        }
        .onExitCommand {
            if let onClose { onClose() } else { onDone() }
        }
        .animation(reduceMotion ? nil : AppMotion.content, value: launchError)
        .onAppear { updateLaunchStatus() }
    }

    private func settingsForm<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Form(content: content)
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 0, for: .scrollContent)
    }

    @ViewBuilder
    private var generalSettings: some View {
        Section(L10n.text("通用", "General", lang: appLanguage)) {
            Toggle(isOn: Binding(get: { launchAtLogin }, set: updateLaunchAtLogin)) {
                Label(L10n.text("开机启动", "Launch at Login", lang: appLanguage), systemImage: "power")
            }
            .toggleStyle(.switch)

            if let launchError {
                Label(launchError, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .transition(reduceMotion ? .identity : .move(edge: .top).combined(with: .opacity))
            }

            Picker(selection: $refreshMinutes) {
                Text(L10n.text("1 分钟", "1 min", lang: appLanguage)).tag(1)
                Text(L10n.text("5 分钟", "5 min", lang: appLanguage)).tag(5)
                Text(L10n.text("10 分钟", "10 min", lang: appLanguage)).tag(10)
            } label: {
                Label(L10n.text("刷新频率", "Refresh Interval", lang: appLanguage), systemImage: "arrow.clockwise")
            }
            .pickerStyle(.menu)
            .onChange(of: refreshMinutes) { _, newValue in
                store.updateRefreshInterval(minutes: newValue)
            }

            Picker(selection: $appLanguage) {
                ForEach(AppLanguage.allCases) { lang in
                    Text(lang.displayName).tag(lang)
                }
            } label: {
                Label(L10n.text("语言", "Language", lang: appLanguage), systemImage: "globe")
            }
            .pickerStyle(.menu)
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
                Label(L10n.text("DeepSeek 登录", "DeepSeek Sign-In", lang: appLanguage), systemImage: "key")
            }
        } header: {
            Text(L10n.text("账户", "Account", lang: appLanguage))
        }

        Section {
            Button(L10n.text("退出 Quota Bar", "Quit Quota Bar", lang: appLanguage)) {
                NotificationCenter.default.post(name: Notification.Name("QuotaBarUserQuit"), object: nil)
            }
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
            launchError = L10n.text("无法更改开机启动设置。", "Could not update Launch at Login.", lang: appLanguage)
        }
    }

    private func updateLaunchStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        launchError = status == .requiresApproval
            ? L10n.text(
                "请在系统设置的「登录项与扩展」中批准 Quota Bar。",
                "Approve Quota Bar in System Settings → Login Items & Extensions.",
                lang: appLanguage
            )
            : nil
    }

    private var deepSeekStatus: (text: String, color: Color) {
        switch store.states[.deepSeek] {
        case .ready(let snapshot):
            return snapshot.tokenUsage != nil || snapshot.requestCount != nil
                ? (L10n.text("已登录，用量统计开启", "Signed in, usage enabled", lang: appLanguage), .green)
                : (L10n.text("已连接", "Connected", lang: appLanguage), .green)
        case .notDetected:
            return (L10n.text("未检测到 DSH 登录", "DSH login not detected", lang: appLanguage), Color.secondary)
        case .unavailable:
            return (L10n.text("登录已失效或不可用", "Session expired or unavailable", lang: appLanguage), .orange)
        case .loading, .none:
            return (L10n.text("检测中…", "Checking…", lang: appLanguage), Color.secondary)
        }
    }
}

private struct ClosePanelButton: View {
    let action: () -> Void
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.zh

    var body: some View {
        Button(action: action) {
            Label(L10n.text("关闭面板", "Close Panel", lang: language), systemImage: "xmark")
                .labelStyle(.iconOnly)
        }
        .buttonStyle(.glass)
        .buttonBorderShape(.circle)
        .help(L10n.text("关闭面板", "Close Panel", lang: language))
    }
}
