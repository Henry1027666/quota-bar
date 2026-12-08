import SwiftUI

enum PanelLocation: String, CaseIterable, Identifiable {
    case menuBar, notch, left, right
    var id: Self { self }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .menuBar: L10n.text("菜单栏", "Menu Bar", lang: language)
        case .notch: L10n.text("刘海", "Notch", lang: language)
        case .left: L10n.text("屏幕左侧", "Left Edge", lang: language)
        case .right: L10n.text("屏幕右侧", "Right Edge", lang: language)
        }
    }
}

enum PanelShortcut: String, CaseIterable, Identifiable {
    case optionShiftQ, controlOptionQ, controlShiftQ, off
    var id: Self { self }

    func title(_ language: AppLanguage) -> String {
        switch self {
        case .optionShiftQ: "⌥⇧Q"
        case .controlOptionQ: "⌃⌥Q"
        case .controlShiftQ: "⌃⇧Q"
        case .off: L10n.text("关闭", "Off", lang: language)
        }
    }
}

struct PanelPreferences: Equatable {
    static let locationKey = "panelLocation"
    static let extraKey = "extraPanelLocation"
    static let edgePositionKey = "edgePanelPosition"
    static let shortcutKey = "panelShortcut"
    static let didChange = Notification.Name("QuotaBarPanelPreferencesDidChange")
    static let shortcutAvailabilityChanged = Notification.Name("QuotaBarPanelShortcutAvailabilityChanged")

    let location: PanelLocation
    let extra: PanelLocation?
    let edgePosition: Double
    let shortcut: PanelShortcut

    init(defaults: UserDefaults = .standard) {
        location = defaults.string(forKey: Self.locationKey).flatMap(PanelLocation.init(rawValue:)) ?? .menuBar
        let savedExtra = defaults.string(forKey: Self.extraKey).flatMap(PanelLocation.init(rawValue:))
        extra = savedExtra == location || savedExtra == .menuBar || location == .menuBar ? nil : savedExtra
        edgePosition = defaults.object(forKey: Self.edgePositionKey) == nil
            ? 0.5 : min(0.85, max(0.15, defaults.double(forKey: Self.edgePositionKey)))
        shortcut = defaults.string(forKey: Self.shortcutKey).flatMap(PanelShortcut.init(rawValue:)) ?? .optionShiftQ
    }
}

struct PanelLocationSettings: View {
    @AppStorage(PanelPreferences.locationKey) private var location = PanelLocation.menuBar
    @AppStorage(PanelPreferences.extraKey) private var extra = PanelLocation.menuBar
    @AppStorage(PanelPreferences.edgePositionKey) private var edgePosition = 0.5
    @AppStorage(PanelPreferences.shortcutKey) private var shortcut = PanelShortcut.optionShiftQ
    @AppStorage(AppLanguage.storageKey) private var language = AppLanguage.zh
    @State private var shortcutAvailable = true

    var body: some View {
        Section(L10n.text("显示位置", "Panel Location", lang: language)) {
            Picker(L10n.text("主入口", "Primary Location", lang: language), selection: $location) {
                ForEach(PanelLocation.allCases) { item in
                    Text(item.title(language)).tag(item)
                }
            }
            if location != .menuBar {
                Picker(L10n.text("第二入口", "Secondary Location", lang: language), selection: $extra) {
                    Text(L10n.text("关闭", "Off", lang: language)).tag(PanelLocation.menuBar)
                    ForEach(PanelLocation.allCases.filter { $0 != location && $0 != .menuBar }) { item in
                        Text(item.title(language)).tag(item)
                    }
                }
                Text(L10n.text("鼠标移到指定位置即可打开完整面板。", "Hover at the selected location to open the full dashboard.", lang: language))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if location == .left || location == .right ||
                (location != .menuBar && (extra == .left || extra == .right)) {
                Slider(value: $edgePosition, in: 0.15...0.85) {
                    Text(L10n.text("侧边触发点", "Edge Trigger Height", lang: language))
                } minimumValueLabel: {
                    Text(L10n.text("上", "Top", lang: language))
                } maximumValueLabel: {
                    Text(L10n.text("下", "Bottom", lang: language))
                }
                .accessibilityValue(edgePosition.formatted(.percent.precision(.fractionLength(0))))
            }
            Picker(L10n.text("全局快捷键", "Global Shortcut", lang: language), selection: $shortcut) {
                ForEach(PanelShortcut.allCases) { item in
                    Text(item.title(language)).tag(item)
                }
            }
            if !shortcutAvailable {
                Text(L10n.text("无法注册此快捷键，请选择另一组。", "This shortcut could not be registered. Choose another combination.", lang: language))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onChange(of: location) { _, value in
            if extra == value { extra = .menuBar }
            notify()
        }
        .onChange(of: extra) { _, _ in notify() }
        .onChange(of: edgePosition) { _, _ in notify() }
        .onChange(of: shortcut) { _, _ in notify() }
        .onReceive(NotificationCenter.default.publisher(for: PanelPreferences.shortcutAvailabilityChanged)) { note in
            shortcutAvailable = note.object as? Bool ?? true
        }
        .onAppear { notify() }
    }

    private func notify() {
        NotificationCenter.default.post(name: PanelPreferences.didChange, object: nil)
    }
}
