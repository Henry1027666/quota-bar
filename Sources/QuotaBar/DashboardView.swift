import AppKit
import Charts
import ServiceManagement
import SwiftUI

struct DashboardView: View {
    static let panelSize = CGSize(width: 496, height: 624)
    static let settingsSize = CGSize(width: panelSize.width, height: 332)
    private static let panelInset: CGFloat = 16

    @ObservedObject var store: QuotaStore
    private let onResize: (CGSize) -> Void
    @State private var selection: ProviderKind?
    @State private var period: TrendPeriod = .all
    @State private var showSettings = false
    @State private var hoveredKind: ProviderKind?
    @State private var headerHeight: CGFloat?
    @State private var contentHeight: CGFloat?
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

    private var dashboardSize: CGSize {
        guard let headerHeight, let contentHeight else { return Self.panelSize }
        let height = min(Self.panelSize.height, ceil(headerHeight + contentHeight + 2 * Self.panelInset))
        return CGSize(width: Self.panelSize.width, height: height)
    }

    var body: some View {
        ZStack {
            if showSettings {
                SettingsView(store: store, onDone: { setSettings(false) })
                    .transition(reduceMotion ? .identity : .opacity)
            } else {
                VStack(spacing: 0) {
                    header
                        .padding(.bottom, 12)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            headerHeight = $0
                        }

                    ScrollView {
                        VStack(spacing: 0) {
                            VStack(spacing: 10) {
                                if let kind = selectedKind {
                                    providerContent(kind)
                                    activity(kinds: [kind])
                                } else if visibleKinds.isEmpty {
                                    ContentUnavailableView(
                                        "未发现可用厂商",
                                        systemImage: "chart.bar.xaxis",
                                        description: Text("登录 Codex、Kimi Code 或 DeepSeek Harness。")
                                    )
                                } else {
                                    overview
                                    activity(kinds: visibleKinds)
                                }
                            }
                            .id(selectedKind)
                            .transition(reduceMotion ? .identity : .opacity)
                        }
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                            contentHeight = $0
                        }
                    }
                    .scrollIndicators(.never, axes: .vertical)
                    .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
                    .defaultScrollAnchor(.top)
                }
                .transition(reduceMotion ? .identity : .opacity)
            }
        }
        .padding(Self.panelInset)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: showSettings)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task { await store.refresh() }
        .onChange(of: dashboardSize) { _, size in
            if !showSettings { onResize(size) }
        }
        .onChange(of: visibleKinds) { _, kinds in
            if let selection, !kinds.contains(selection) { self.selection = nil }
        }
    }

    private func setSettings(_ presented: Bool) {
        showSettings = presented
        onResize(presented ? Self.settingsSize : dashboardSize)
    }

    private func select(_ kind: ProviderKind?) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            selection = kind
        }
    }

    private var header: some View {
        GlassEffectContainer(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    tab("汇总", kind: nil)
                    ForEach(visibleKinds) { kind in
                        tab(kind.name, kind: kind)
                    }
                }
                .buttonBorderShape(.capsule)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("厂商导航")

                Spacer(minLength: 0)
                panelActions
            }
        }
    }

    @ViewBuilder
    private func tab(_ title: String, kind: ProviderKind?) -> some View {
        let selected = selectedKind == kind
        let button = Button {
            select(kind)
        } label: {
            HStack(spacing: 5) {
                if let kind {
                    ProviderLogo(kind: kind)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.callout.weight(selected ? .semibold : .medium))
        }
        .accessibilityAddTraits(selected ? .isSelected : [])

        if selected {
            button.buttonStyle(.glassProminent)
        } else {
            button.buttonStyle(.glass)
        }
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
                            Text(kind.name)
                                .font(.callout.weight(.medium))
                            Spacer()
                            providerStatus(kind)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: 32)
                        .padding(.horizontal, 8)
                        .background(
                            hoveredKind == kind ? Color.primary.opacity(0.055) : .clear,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovering in
                        hoveredKind = hovering ? kind : nil
                    }
                    if kind != visibleKinds.last { Divider() }
                }
            }
            .dashboardCard()
            .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: hoveredKind)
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
                              totals: tokenDeltas(kinds: [kind], states: store.states))
                } else {
                    TokenSummaryCard(
                        kinds: [kind],
                        states: store.states,
                        wallet: isDeepSeekAPI ? displayBalances(kind: kind, snapshot: snapshot)
                            .filter { !$0.label.contains("消费") } : nil,
                        stretch: true
                    )
                }
            }, side: { AccountCard(snapshot: snapshot) })

            if let message = snapshot.message {
                Label(message, systemImage: "info.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .dashboardCard()
            }
            if isDeepSeekAPI {
                APIConsumptionCard(snapshot: snapshot)
            } else if !snapshot.windows.isEmpty,
                      let daily = snapshot.dailyTokens, daily.contains(where: { $0.tokens > 0 }) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("近 30 天 Token 用量").font(.headline)
                    TokenSparkline(daily: daily)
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
            side().frame(width: 148)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func activity(kinds: [ProviderKind]) -> some View {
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
            }

            TrendChartPager(
                kinds: kinds,
                snapshot: { store.states[$0]?.snapshot },
                chartHeight: 142,
                period: $period,
                reloadToken: store.lastRefreshedAt
            )
        }
        .dashboardCard()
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

private extension View {
    func dashboardCard(stretch: Bool = false) -> some View {
        padding(12)
            .frame(maxWidth: .infinity, maxHeight: stretch ? .infinity : nil, alignment: .topLeading)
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
        .dashboardCard(stretch: true)
    }
}

private struct AccountCard: View {
    let snapshot: ProviderSnapshot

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
        .dashboardCard(stretch: true)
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

private struct APIConsumptionCard: View {
    let snapshot: ProviderSnapshot

    var body: some View {
        let totals = ["今日消费", "近30天消费", "累计消费"].compactMap { label in
            let amounts = snapshot.balances.filter { $0.label == label }
            return amounts.isEmpty ? nil : (label: label, text: amounts.map(balanceText).joined(separator: " / "))
        }
        let series = Dictionary(grouping: snapshot.dailyCosts, by: \.currency)
            .filter { $0.value.contains { $0.amount != 0 } }

        VStack(alignment: .leading, spacing: 8) {
            Text("平台消费").font(.headline)
            if totals.isEmpty && series.isEmpty {
                Text("暂无消费数据").font(.callout).foregroundStyle(.secondary)
            }
            if !totals.isEmpty {
                balanceMetrics(totals)
            }
            if !series.isEmpty {
                HStack(spacing: 10) {
                    ForEach(series.sorted(by: { $0.key < $1.key }), id: \.key) { currency, points in
                        Chart(points, id: \.day) { point in
                            BarMark(
                                x: .value("日期", point.day, unit: .day),
                                y: .value("消费", point.amount)
                            )
                            .cornerRadius(2)
                            .foregroundStyle(Color.accentColor.opacity(0.65))
                        }
                        .chartXAxis(.hidden)
                        .chartYAxis(.hidden)
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .accessibilityLabel("近 30 天平台消费，\(currency)")
                        .help("近 30 天平台消费 · \(currency)")
                    }
                }
            }
        }
        .dashboardCard()
    }
}

@MainActor
private func balanceMetrics(_ values: [(label: String, text: String)]) -> some View {
    HStack(alignment: .top, spacing: 12) {
        ForEach(values, id: \.label) { value in
            metric(value.label, value.text)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct TokenSummaryCard: View {
    let kinds: [ProviderKind]
    let states: [ProviderKind: ProviderState]
    var wallet: [(label: String, text: String)]? = nil
    var stretch = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let wallet {
                Text("API 钱包").font(.headline)
                if wallet.isEmpty {
                    Text("暂无余额数据").font(.caption).foregroundStyle(.secondary)
                } else {
                    balanceMetrics(wallet)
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
        .dashboardCard(stretch: stretch)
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
        .frame(height: 36)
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
            .animation(reduceMotion ? nil : .smooth(duration: 0.24), value: value)
    }
}

private struct SettingsView: View {
    @ObservedObject var store: QuotaStore
    let onDone: () -> Void
    @State private var launchAtLogin = false
    @State private var launchError: String?
    @AppStorage(QuotaStore.refreshIntervalKey) private var refreshMinutes = 5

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
