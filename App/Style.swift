import SwiftUI

extension Color {
    static let paper = adaptive(light: 0xF8F0E2, dark: 0x1D1814)
    static let sand = adaptive(light: 0xECE1CF, dark: 0x382F28)
    static let ink = adaptive(light: 0x2A241D, dark: 0xF1E9DC)
    static let softInk = adaptive(light: 0x6B6051, dark: 0xA69A89)
    static let clay = adaptive(light: 0xC0623F, dark: 0xCF7450)
    /// Clay dark or light enough to read as small text on paper.
    static let clayText = adaptive(light: 0xA84C2A, dark: 0xE08E6C)

    private static func adaptive(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        })
    }
}

extension Font {
    static let headline34 = Font.system(size: 34, weight: .bold)
    static let meta = Font.system(size: 11, design: .monospaced)
}

extension Animation {
    /// Eases out to a stop with no overshoot.
    static let settle = Animation.smooth(duration: 0.22, extraBounce: 0)
}

/// Flat paper with a light, still grain.
struct Paper: View {
    var body: some View {
        Color.paper.overlay {
            if let grain = Self.grain {
                Image(decorative: grain, scale: 2).resizable(resizingMode: .tile).opacity(0.05)
            }
        }
        .ignoresSafeArea()
    }

    private static let grain: CGImage? = {
        let side = 256
        var random = SystemRandomNumberGenerator()
        let pixels = Data((0..<side * side).map { _ in UInt8.random(in: 0...255, using: &random) })
        guard let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: side,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }()
}

struct QuietField: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .foregroundStyle(Color.ink)
            .padding(.horizontal, 14)
            .frame(height: 40)
            .background(Color.sand, in: .rect(cornerRadius: 12))
    }
}

/// Placeholder text dark enough to read. macOS ignores a color set on a field's own prompt.
struct Placeholder: ViewModifier {
    let label: LocalizedStringKey
    let shown: Bool

    init(_ label: LocalizedStringKey, shown: Bool) {
        self.label = label
        self.shown = shown
    }

    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            if shown {
                Text(label).font(.system(size: 14)).foregroundStyle(Color.softInk)
                    .padding(.leading, 14)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// A filled button: a circle around an icon, a capsule around a word. Clay unless it is `quiet`.
struct ClayButton: ButtonStyle {
    var quiet = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(filled ? Color.white : quiet ? Color.ink : Color.softInk)
            .frame(minWidth: 40, minHeight: 40)
            .background(filled ? Color.clay : Color.sand, in: .capsule)
            .contentShape(.capsule)
            .scaleEffect(configuration.isPressed ? 0.94 : 1)
            .animation(.settle, value: configuration.isPressed)
            .animation(.settle, value: filled)
    }

    private var filled: Bool { isEnabled && !quiet }
}

/// Small text that brightens under the pointer.
struct QuietButton: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13))
            .foregroundStyle(hovering ? Color.ink : Color.softInk)
            .contentShape(.rect)
            .onHover { hovering = $0 }
            .animation(.settle, value: hovering)
    }
}

/// A round tick that pops when it is set.
struct TickToggle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(configuration.isOn ? Color.clay : Color.sand)
                    Circle().strokeBorder(Color.softInk.opacity(configuration.isOn ? 0 : 0.6))
                    Image(systemName: "checkmark")
                        .font(.system(size: 8, weight: .heavy))
                        .foregroundStyle(.white)
                        .scaleEffect(configuration.isOn ? 1 : 0.2)
                        .opacity(configuration.isOn ? 1 : 0)
                }
                .frame(width: 16, height: 16)
                .animation(reduceMotion ? nil : .settle, value: configuration.isOn)
                configuration.label
            }
        }
        .buttonStyle(QuietButton())
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Fills over two seconds while pressed, then acts. For choices that can't be taken back.
struct HoldButton: View {
    let title: LocalizedStringKey
    let action: () -> Void
    @State private var pressing = false

    var body: some View {
        Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(pressing ? Color.white : Color.ink)
            .padding(.horizontal, 20)
            .frame(height: 40)
            .background {
                Color.sand.overlay(alignment: .leading) {
                    Color.clay.scaleEffect(x: pressing ? 1 : 0, anchor: .leading)
                }
            }
            .clipShape(.capsule)
            .contentShape(.capsule)
            .onLongPressGesture(minimumDuration: 2, perform: action) { down in
                withAnimation(down ? .linear(duration: 2) : .settle) { pressing = down }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, action)
    }
}

/// A thin clay line that travels while something is happening.
struct WorkingLine: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { area in
            let length = area.size.width / 4
            if reduceMotion {
                Capsule().fill(Color.clay)
            } else {
                Capsule().fill(Color.clay)
                    .frame(width: length)
                    .phaseAnimator([false, true]) { line, there in
                        line.offset(x: there ? area.size.width - length : 0)
                    } animation: { _ in .easeInOut(duration: 0.9) }
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}
