import Foundation
import Testing
@testable import QuotaBar

@Test func notchStagesShareTheHardwareAnchorOnAnOffsetDisplay() throws {
    let screen = CGRect(x: -1512, y: 850, width: 1512, height: 982)
    let notch = CGRect(x: screen.midX - 90, y: screen.maxY - 38, width: 180, height: 38)
    let anchor = try #require(PanelAnchor(location: .notch, screen: screen, visible: screen,
                                           notch: notch, edgePosition: 0.5))
    for frame in [anchor.collapsed, anchor.expanded] {
        #expect(frame.midX == notch.midX)
        #expect(frame.maxY == screen.maxY)
        #expect(screen.contains(frame))
    }
    #expect(anchor.expanded.width / anchor.expanded.height >= 2)
    #expect(anchor.expanded(height: 652).maxY == screen.maxY)
    #expect(anchor.expanded(height: 652).height == 652)
    for count in [5, 6] {
        let requestedWidth = DashboardView.notchWidth(providerCount: count)
        let large = anchor.expanded(width: requestedWidth, height: 420)
        #expect(large.width > anchor.expanded.width)
        #expect(large.midX == notch.midX)
        #expect(large.maxY == screen.maxY)
    }
    #expect(anchor.expanded.width == 800)
    #expect(anchor.expanded.height - anchor.headerInset >= 234)
    #expect(anchor.expanded.width / anchor.expanded.height <= notch.width / notch.height)
    #expect(anchor.trigger.contains(CGPoint(x: notch.midX, y: notch.minY - 30)))
    #expect(anchor.trigger.contains(CGPoint(x: notch.minX - 6, y: notch.minY - 12)))
    #expect(anchor.trigger.contains(CGPoint(x: notch.midX, y: screen.maxY - 1)))
    #expect(!anchor.trigger.contains(CGPoint(x: notch.minX - 30, y: notch.midY)))
    #expect(PanelAnchor(location: .notch, screen: screen, visible: screen, notch: nil, edgePosition: 0.5) == nil)
}

@Test func sidePanelsUseTheAvailableEdgeAndFitTheVisibleFrame() throws {
    let screen = CGRect(x: -1400, y: -200, width: 1400, height: 850)
    let visible = CGRect(x: -1340, y: -200, width: 1340, height: 825)
    let left = try #require(PanelAnchor(location: .left, screen: screen, visible: visible,
                                         notch: nil, edgePosition: 0.15))
    let right = try #require(PanelAnchor(location: .right, screen: screen, visible: visible,
                                          notch: nil, edgePosition: 0.85))
    #expect(left.expanded.minX == visible.minX)
    #expect(right.expanded.maxX == visible.maxX)
    #expect(visible.contains(left.expanded))
    #expect(visible.contains(right.expanded))
    #expect(left.trigger.midY > right.trigger.midY)
}

@Test func outerDisplayEdgesRecognizePhysicalPixelsAndAvoidDockInterior() throws {
    let screen = CGRect(x: -2560, y: 0, width: 2560, height: 1440)
    let visible = CGRect(x: -2500, y: 0, width: 2500, height: 1410)
    let left = try #require(PanelAnchor(location: .left, screen: screen, visible: visible,
                                         notch: nil, edgePosition: 0.5))
    let right = try #require(PanelAnchor(location: .right, screen: screen, visible: visible,
                                          notch: nil, edgePosition: 0.5))
    #expect(left.containsTrigger(CGPoint(x: screen.minX, y: left.point.y)))
    #expect(left.containsTrigger(CGPoint(x: visible.minX + 8, y: left.point.y + 70)))
    #expect(!left.containsTrigger(CGPoint(x: screen.minX + 30, y: left.point.y)))
    #expect(!left.containsTrigger(CGPoint(x: screen.minX, y: visible.maxY - 5)))
    #expect(right.containsTrigger(CGPoint(x: screen.maxX, y: right.point.y)))
}

@Test func secondaryLocationIsDistinctAndDisabledInMenuBarMode() throws {
    let suite = "QuotaBar.PanelPreferencesTests.\(UUID())"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(PanelLocation.left.rawValue, forKey: PanelPreferences.extraKey)
    #expect(PanelPreferences(defaults: defaults).extra == nil)
    defaults.set(PanelLocation.left.rawValue, forKey: PanelPreferences.locationKey)
    #expect(PanelPreferences(defaults: defaults).extra == nil)
    defaults.set(PanelLocation.notch.rawValue, forKey: PanelPreferences.locationKey)
    #expect(PanelPreferences(defaults: defaults).extra == .left)
}

@Test func notchContourCoversTheCutoutAndTopStripAsOneSurface() {
    let bounds = CGRect(x: 0, y: 0, width: 620, height: 175)
    let shape = NotchPanelShape().path(in: bounds)
    for x in [20.0, 95.0, 310.0, 525.0, 600.0] {
        #expect(shape.contains(CGPoint(x: x, y: 1)))
        #expect(shape.contains(CGPoint(x: x, y: 32)))
    }
    #expect(!shape.contains(CGPoint(x: 1, y: 174)))
}
