import AppKit
import Carbon
import SwiftUI

struct PanelAnchor: Equatable {
    let location: PanelLocation
    let screen: CGRect
    let visible: CGRect
    let point: CGPoint
    let trigger: CGRect
    let notchWidth: CGFloat
    let notchDepth: CGFloat

    init?(location: PanelLocation, screen display: NSScreen, edgePosition: Double) {
        let notch: CGRect?
        if let left = display.auxiliaryTopLeftArea, let right = display.auxiliaryTopRightArea,
           !left.isEmpty, !right.isEmpty, display.safeAreaInsets.top > 0 {
            let depth = display.safeAreaInsets.top
            // The auxiliary areas describe the visible strips beside the camera.
            // Use their widths, then place the gap in the global mouse coordinate space.
            let width = display.frame.width - left.width - right.width
            notch = CGRect(x: display.frame.minX + left.width, y: display.frame.maxY - depth,
                           width: max(0, width), height: depth)
        } else {
            notch = nil
        }
        self.init(location: location, screen: display.frame, visible: display.visibleFrame,
                  notch: notch, edgePosition: edgePosition)
    }

    init?(location: PanelLocation, screen: CGRect, visible: CGRect, notch: CGRect?, edgePosition: Double) {
        guard location != .menuBar else { return nil }
        self.location = location
        self.screen = screen
        self.visible = visible
        if location == .notch {
            guard let notch, !notch.isEmpty else { return nil }
            notchWidth = notch.width
            notchDepth = notch.height
            point = CGPoint(x: notch.midX, y: screen.maxY)
            trigger = CGRect(x: notch.minX - 12, y: notch.minY - 32,
                             width: notchWidth + 24, height: notchDepth + 33)
        } else {
            notchWidth = 0
            notchDepth = 0
            // When a visible Dock occupies this edge, stop the panel at the Dock's inner edge.
            let x = location == .left ? visible.minX : visible.maxX
            point = CGPoint(x: x, y: visible.maxY - visible.height * edgePosition)
            let height = min(320, max(150, visible.height * 0.22), visible.height)
            let y = min(visible.maxY - height, max(visible.minY, point.y - height / 2))
            let xStart = location == .left ? x : x - 20
            trigger = CGRect(x: xStart, y: y, width: location == .left ? 20 : 21, height: height)
        }
    }

    func containsTrigger(_ pointer: CGPoint) -> Bool {
        if trigger.contains(pointer) { return true }
        // If the Dock claims the edge, also recognize the physical outermost pixels.
        guard pointer.y >= trigger.minY, pointer.y < trigger.maxY else { return false }
        switch location {
        case .left: return pointer.x >= screen.minX && pointer.x < screen.minX + 4
        case .right: return pointer.x <= screen.maxX && pointer.x > screen.maxX - 4
        default: return false
        }
    }

    var headerInset: CGFloat { notchDepth }

    var collapsed: CGRect {
        rect(size: location == .notch ? CGSize(width: notchWidth, height: notchDepth) : CGSize(width: 1, height: 44))
    }

    var expanded: CGRect { expanded(height: DashboardView.notchMinimumHeight) }

    func expanded(width requestedWidth: CGFloat? = nil, height: CGFloat) -> CGRect {
        if location == .notch {
            let width = min(screen.width - 40, requestedWidth ?? 800)
            return rect(size: CGSize(width: width, height: min(height, screen.height - 36)))
        }
        return rect(size: CGSize(width: min(480, visible.width - 16), height: min(648, visible.height - 20)))
    }

    private func rect(size: CGSize) -> CGRect {
        if location == .notch {
            return CGRect(x: point.x - size.width / 2, y: point.y - size.height,
                          width: size.width, height: size.height)
        }
        let y = min(visible.maxY - size.height, max(visible.minY, point.y - size.height / 2))
        return CGRect(x: location == .left ? point.x : point.x - size.width,
                      y: y, width: size.width, height: size.height)
    }
}

private final class FloatingPanelHost<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class QuotaFloatingWindow: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        // The controller computes bounds. AppKit must not move the notch stem below the menu bar.
        frameRect
    }
}

@MainActor
private final class PanelPresentation: ObservableObject {
    @Published var revealed = false
    @Published var size: CGSize?
}

@MainActor
final class FloatingQuotaPanel: NSObject {
    private let store: QuotaStore
    private var anchors: [PanelAnchor] = []
    private var active: PanelAnchor?
    private var isOpen = false
    private var stayOpen = false
    private var window: QuotaFloatingWindow?
    private var hover: PanelAnchor?
    private var hoverStart = 0.0
    private var leaveStart: TimeInterval?
    private var suppressHover = false
    private var monitor: DispatchSourceTimer?
    private var localEvents: Any?
    private var outsideEvents: Any?
    private var pointerEvents: Any?
    private let presentation = PanelPresentation()
    private var hideAt: TimeInterval?
    var hasLocation: Bool { !anchors.isEmpty }

    init(store: QuotaStore) {
        self.store = store
        super.init()
    }

    func configure(_ preferences: PanelPreferences) {
        let previous = anchors
        let displays = NSScreen.screens
        anchors = [preferences.location, preferences.extra].compactMap { $0 }.flatMap { location -> [PanelAnchor] in
            switch location {
            case .menuBar:
                return []
            case .notch:
                return Array(displays.lazy.compactMap {
                    PanelAnchor(location: location, screen: $0, edgePosition: preferences.edgePosition)
                }.prefix(1))
            case .left, .right:
                return displays.compactMap {
                    PanelAnchor(location: location, screen: $0, edgePosition: preferences.edgePosition)
                }
            }
        }

        if anchors.isEmpty {
            reset()
            monitor?.cancel()
            monitor = nil
            if let pointerEvents { NSEvent.removeMonitor(pointerEvents) }
            pointerEvents = nil
            stopClickMonitoring()
            return
        }
        if monitor == nil { startPolling() }
        if pointerEvents == nil {
            pointerEvents = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
                let mouse = NSEvent.mouseLocation
                Task { @MainActor in self?.updateHover(at: mouse) }
            }
        }
        if previous != anchors, let active {
            if let replacement = anchors.first(where: { $0.location == active.location && $0.screen == active.screen }),
               isOpen {
                self.active = replacement
                let size = presentation.size ?? replacement.expanded.size
                let frame = replacement.expanded(width: size.width, height: size.height)
                presentation.size = frame.size
                window?.setFrame(frame, display: false)
                if active.expanded.size != replacement.expanded.size || active.headerInset != replacement.headerInset {
                    installContent(for: replacement)
                }
            } else {
                reset()
            }
        }
    }

    func toggle() -> Bool {
        guard let primary = anchors.first else { return false }
        let mouse = NSEvent.mouseLocation
        let target = anchors.first { $0.location == primary.location && $0.screen.contains(mouse) }
        let anchor = isOpen ? (active ?? primary) : (target ?? primary)
        if isOpen { dismiss() } else { open(anchor, stayOpen: true) }
        return true
    }

    private func dismiss() {
        guard isOpen, let active else { return }
        isOpen = false
        stayOpen = false
        hover = nil
        leaveStart = nil
        let mouse = NSEvent.mouseLocation
        suppressHover = active.containsTrigger(mouse) || active.trigger.insetBy(dx: -8, dy: -8).contains(mouse)
        stopClickMonitoring()
        window?.ignoresMouseEvents = true
        presentation.revealed = false
        hideAt = ProcessInfo.processInfo.systemUptime + 0.18
    }

    private func reset() {
        hideAt = nil
        presentation.revealed = false
        active = nil
        hover = nil
        leaveStart = nil
        isOpen = false
        stayOpen = false
        suppressHover = false
        stopClickMonitoring()
        window?.orderOut(nil)
    }

    private func open(_ anchor: PanelAnchor, stayOpen: Bool = false) {
        if window == nil {
            let panel = QuotaFloatingWindow(contentRect: anchor.expanded,
                                    styleMask: [.borderless, .nonactivatingPanel],
                                    backing: .buffered, defer: false)
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.isReleasedWhenClosed = false
            window = panel
        }
        guard let window else { return }
        window.level = anchor.location == .notch
            ? NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            : .statusBar
        if active != anchor {
            let frame = anchor.expanded(
                width: DashboardView.notchWidth(providerCount: sortedVisibleKinds(states: store.states).count),
                height: anchor.expanded.height
            )
            presentation.size = frame.size
            window.setFrame(frame, display: false)
            installContent(for: anchor)
        }
        hideAt = nil
        active = anchor
        isOpen = true
        self.stayOpen = stayOpen
        leaveStart = nil
        window.becomesKeyOnlyIfNeeded = !stayOpen
        window.ignoresMouseEvents = false
        window.orderFrontRegardless()
        if stayOpen { window.makeKey() }
        startClickMonitoring()
        presentation.revealed = true
    }

    private func installContent(for anchor: PanelAnchor) {
        let content = FloatingPanelHost(rootView: FloatingPanelSurface(
            store: store, anchor: anchor, presentation: presentation,
            onClose: { [weak self] in self?.dismiss() },
            onResize: { [weak self] size in
                Task { @MainActor in self?.resizeNotch(to: size) }
            }
        ))
        content.sizingOptions = []
        window?.contentView = content
    }

    private func resizeNotch(to size: CGSize) {
        guard let active, active.location == .notch, let window else { return }
        let frame = active.expanded(width: size.width, height: size.height)
        guard abs(window.frame.width - frame.width) > 1 || abs(window.frame.height - frame.height) > 1 else { return }
        presentation.size = frame.size
        // Resize once per content change, outside SwiftUI's layout pass.
        window.setFrame(frame, display: false)
    }

    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(32), leeway: .milliseconds(4))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
        monitor = timer
        timer.resume()
    }

    private func tick() {
        if let hideAt, ProcessInfo.processInfo.systemUptime >= hideAt {
            self.hideAt = nil
            window?.orderOut(nil)
        }
        updateHover(at: NSEvent.mouseLocation)
    }

    private func updateHover(at mouse: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if isOpen, let active {
            // Follow the final bounds while opening so the pointer can move straight to a control.
            if stayOpen || active.containsTrigger(mouse) || window?.frame.insetBy(dx: -6, dy: -6).contains(mouse) == true {
                leaveStart = nil
            } else if let leaveStart, now - leaveStart >= 0.28 {
                dismiss()
            } else if leaveStart == nil {
                leaveStart = now
            }
            return
        }
        let candidate = anchors.first { $0.containsTrigger(mouse) }
        if suppressHover {
            if candidate == nil { suppressHover = false }
            return
        }
        if candidate != hover {
            hoverStart = now
            hover = candidate
        }
        if let candidate, NSEvent.pressedMouseButtons == 0,
           candidate.location == .notch || now - hoverStart >= 0.14 {
            open(candidate)
        }
    }

    private func startClickMonitoring() {
        guard localEvents == nil else { return }
        localEvents = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.isOpen, event.window === self.window else { return false }
                if event.type == .keyDown {
                    guard event.keyCode == 53 else { return false }
                    self.dismiss()
                    return true
                }
                self.window?.becomesKeyOnlyIfNeeded = false
                self.window?.makeKey()
                return false
            }
            return consumed ? nil : event
        }
        outsideEvents = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            let mouse = NSEvent.mouseLocation
            Task { @MainActor in
                guard let self, self.window?.frame.contains(mouse) == false else { return }
                self.dismiss()
            }
        }
    }

    private func stopClickMonitoring() {
        if let localEvents { NSEvent.removeMonitor(localEvents) }
        if let outsideEvents { NSEvent.removeMonitor(outsideEvents) }
        localEvents = nil
        outsideEvents = nil
    }
}

@MainActor
final class QuotaPanelHotKey {
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private let action: () -> Void

    init(action: @escaping () -> Void) {
        self.action = action
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let context, let event else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr, identifier.signature == 0x51744272, identifier.id == 1 else {
                return OSStatus(eventNotHandledErr)
            }
            MainActor.assumeIsolated {
                Unmanaged<QuotaPanelHotKey>.fromOpaque(context).takeUnretainedValue().action()
            }
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    func register(_ shortcut: PanelShortcut) -> Bool {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        let modifiers: Int
        switch shortcut {
        case .off: return true
        case .optionShiftQ: modifiers = optionKey | shiftKey
        case .controlOptionQ: modifiers = controlKey | optionKey
        case .controlShiftQ: modifiers = controlKey | shiftKey
        }
        guard handler != nil else { return false }
        return RegisterEventHotKey(UInt32(kVK_ANSI_Q), UInt32(modifiers),
                                   EventHotKeyID(signature: 0x51744272, id: 1),
                                   GetApplicationEventTarget(), 0, &hotKey) == noErr
    }
}

struct NotchPanelShape: Shape {
    func path(in rect: CGRect) -> Path {
        guard rect.width > 0, rect.height > 0 else { return Path() }
        let radius = min(22, rect.width / 4, rect.height / 2)
        let lip = min(9, radius / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - lip, y: rect.minY + lip),
                          control: CGPoint(x: rect.maxX - lip, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - lip, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - lip - radius, y: rect.maxY),
                          control: CGPoint(x: rect.maxX - lip, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + lip + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + lip, y: rect.maxY - radius),
                          control: CGPoint(x: rect.minX + lip, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + lip, y: rect.minY + lip))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.minY),
                          control: CGPoint(x: rect.minX + lip, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

private struct FloatingPanelSurface: View {
    @ObservedObject var store: QuotaStore
    let anchor: PanelAnchor
    @ObservedObject var presentation: PanelPresentation
    let onClose: () -> Void
    let onResize: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var alignment: Alignment {
        switch anchor.location {
        case .notch, .menuBar: .top
        case .left: .leading
        case .right: .trailing
        }
    }

    private var shape: AnyShape {
        switch anchor.location {
        case .notch, .menuBar:
            AnyShape(NotchPanelShape())
        case .left:
            AnyShape(UnevenRoundedRectangle(bottomTrailingRadius: 22, topTrailingRadius: 22))
        case .right:
            AnyShape(UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 22))
        }
    }

    var body: some View {
        let size = presentation.size ?? anchor.expanded.size
        let collapsed = anchor.collapsed.size
        let revealed = presentation.revealed
        DashboardView(store: store, horizontal: anchor.location == .notch,
                      notchInset: anchor.headerInset, onClose: onClose, onResize: onResize)
            .frame(width: size.width, height: size.height)
            .background(.black)
            .mask(alignment: alignment) {
                shape.frame(width: revealed || reduceMotion ? size.width : collapsed.width,
                            height: revealed || reduceMotion ? size.height : collapsed.height)
            }
            .opacity(revealed || !reduceMotion ? 1 : 0)
            .animation(.easeOut(duration: reduceMotion ? 0.10 : (revealed ? 0.20 : 0.16)),
                       value: revealed)
            .environment(\.colorScheme, .dark)
    }
}
