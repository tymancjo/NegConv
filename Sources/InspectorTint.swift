import SwiftUI

/// Optional colour coding of the inspector, one colour per stage of the pipeline, so a section
/// can be found by colour while scrolling. View ▸ Coloured Inspector Sections turns it off.
/// (macOS grouped Forms ignore `listRowBackground`, so the colour goes on the section header:
/// a tinted bar with a solid stripe and coloured title.)
enum InspectorTint {
    static let storageKey = "NegConv.colouredInspector"

    static let inversion = Color.orange      // film base, density points, roll
    static let exposure = Color.yellow       // exposure & white balance
    static let layers = Color.purple         // local adjustments
    static let tone = Color.blue             // paper / base curve, levels, curves
    static let color = Color.green           // colour mixer, saturation
    static let detail = Color.teal           // sharpening, spots
}

private struct InspectorTintKey: EnvironmentKey {
    static let defaultValue: Color? = nil
}

extension EnvironmentValues {
    var inspectorTint: Color? {
        get { self[InspectorTintKey.self] }
        set { self[InspectorTintKey.self] = newValue }
    }
}

extension View {
    /// Colour for the section's `InspectorHeader` (see `InspectorTint`).
    func inspectorTint(_ color: Color) -> some View { environment(\.inspectorTint, color) }
}

/// Section header that shows the section's tint when colour coding is on.
struct InspectorHeader: View {
    @AppStorage(InspectorTint.storageKey) private var enabled = true
    @Environment(\.inspectorTint) private var tint
    @Environment(\.colorScheme) private var scheme
    let title: String

    init(_ title: String) { self.title = title }

    var body: some View {
        if enabled, let tint {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(tint)
                    .frame(width: 4, height: 16)
                Text(title)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(scheme == .dark ? 0.30 : 0.25),
                        in: RoundedRectangle(cornerRadius: 6))
        } else {
            Text(title)
        }
    }
}
