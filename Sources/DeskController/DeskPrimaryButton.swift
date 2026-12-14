import SwiftUI

/// Keep the primary action readable when this window is inactive or the control is unavailable.
struct DeskPrimaryButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var size
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    var destructive = false
    private var fill: Color {
        if !enabled { return .primary.opacity(scheme == .dark ? 0.13 : 0.08) }
        return destructive ? Color(red: 0.76, green: 0.13, blue: 0.12) : Color(red: 0.14, green: 0.33, blue: 0.83)
    }
    func makeBody(configuration: Configuration) -> some View {
        let large = size == .large || size == .extraLarge
        let shape = RoundedRectangle(cornerRadius: large ? 9 : 7, style: .continuous)
        configuration.label
            .fontWeight(.medium)
            .lineLimit(1)
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .padding(.horizontal, large ? 16 : 12)
            .frame(minHeight: large ? 34 : (size == .small ? 23 : 27))
            .background(fill, in: shape)
            .overlay { if differentiate { shape.strokeBorder(.primary.opacity(0.22)) } }
            .contentShape(shape)
            .brightness(enabled && configuration.isPressed ? -0.09 : 0)
    }
}
