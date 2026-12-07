import SwiftUI

enum AppMotion {
    static let selection = Animation.spring(response: 0.38, dampingFraction: 0.86)
    static let page = Animation.smooth(duration: 0.32)
    static let content = Animation.smooth(duration: 0.34)
    static let chart = Animation.smooth(duration: 0.36)
    static let value = Animation.snappy(duration: 0.28)
    static let progress = Animation.smooth(duration: 0.4)
    static let hover = Animation.easeOut(duration: 0.16)
    static let press = Animation.snappy(duration: 0.14)
}

struct AppPressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(reduceMotion || !configuration.isPressed ? 1 : 0.97)
            .opacity(configuration.isPressed ? 0.82 : 1)
            .animation(reduceMotion ? nil : AppMotion.press, value: configuration.isPressed)
    }
}
