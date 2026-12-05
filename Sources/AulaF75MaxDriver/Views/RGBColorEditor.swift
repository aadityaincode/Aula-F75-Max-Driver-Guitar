import AppKit
import SwiftUI

extension Color {
    /// 0xRRGGBB in sRGB.
    var rgb24: Int {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? .systemBlue
        let red = max(0, min(255, Int((ns.redComponent * 255).rounded())))
        let green = max(0, min(255, Int((ns.greenComponent * 255).rounded())))
        let blue = max(0, min(255, Int((ns.blueComponent * 255).rounded())))
        return (red << 16) | (green << 8) | blue
    }

    init(rgb24 value: Int) {
        self.init(.sRGB,
                  red: Double((value >> 16) & 0xff) / 255,
                  green: Double((value >> 8) & 0xff) / 255,
                  blue: Double(value & 0xff) / 255)
    }
}

/// A colour well plus exact red, green and blue numbers (0–255), for
/// matching a colour precisely. Either one updates the other.
struct RGBColorEditor: View {
    @Binding var color: Color

    var body: some View {
        HStack(spacing: 10) {
            ColorPicker(L10n.text("Pick a colour"), selection: $color, supportsOpacity: false)
                .labelsHidden()
            channel("R", shift: 16)
            channel("G", shift: 8)
            channel("B", shift: 0)
        }
    }

    private func channel(_ name: String, shift: Int) -> some View {
        HStack(spacing: 3) {
            Text(name)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextField(name, value: Binding(
                get: { (color.rgb24 >> shift) & 0xff },
                set: { newValue in
                    let value = min(max(newValue, 0), 255)
                    color = Color(rgb24: (color.rgb24 & ~(0xff << shift)) | (value << shift))
                }
            ), format: .number)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 46)
            .accessibilityLabel(L10n.format("%@ value, 0 to 255", name))
        }
    }
}
