import AppKit
import KVMCore
import SwiftUI

/// The remote picture on true black. Everything else lives in the strip above it, so nothing covers the picture.
struct LiveView: View {
    let session: Session
    let settings: AppSettings
    let mcp: MCPHost
    @State private var fullScreen = NSApp.windows.contains { $0.styleMask.contains(.fullScreen) }

    var body: some View {
        VStack(spacing: 0) {
            if !fullScreen { ControlStrip(session: session, settings: settings, mcp: mcp) }
            ConsoleView(
                session: session, settings: settings,
                absoluteMouse: session.device.absoluteMouse, hidePointer: settings.hidePointer
            )
            .overlay { VideoStatus(session: session) }
            .overlay(alignment: .bottomTrailing) {
                // Full screen has no strip. The menu bar has the controls.
                if fullScreen, settings.showStats || session.delayTest != nil || mcp.inUse {
                    StatusLine(session: session, settings: settings, mcp: mcp, hint: nil)
                        .padding(.horizontal, 12)
                        .frame(height: ControlStrip.height)
                        .background(.black, in: .rect(topLeadingRadius: 10))
                }
            }
        }
        .background(.black)
        .ignoresSafeArea(edges: fullScreen ? [.horizontal, .bottom] : .all)
        .environment(\.colorScheme, .dark)
        .navigationTitle(session.host)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willEnterFullScreenNotification)) { _ in
            fullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) { _ in
            fullScreen = false
        }
    }
}

/// Stands in for the title bar: one quiet line, and controls that slide in when the pointer reaches it.
struct ControlStrip: View {
    static let height: CGFloat = 32

    let session: Session
    let settings: AppSettings
    let mcp: MCPHost
    @State private var reached = false
    @State private var hint: LocalizedStringKey?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Color.black.gesture(WindowDragGesture())
            // Equal room on both sides keeps the line centered in the window.
            StatusLine(session: session, settings: settings, mcp: mcp, hint: hint)
                .padding(.horizontal, 172)
            StripControls(session: session, settings: settings, hint: $hint)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.trailing, 6)
                .offset(x: reached || reduceMotion ? 0 : 24)
                .opacity(reached ? 1 : 0)
        }
        .frame(height: Self.height)
        .clipped()
        .overlay(alignment: .bottomLeading) {
            if case .running(let progress) = session.delayTest { ProgressLine(progress: progress) }
        }
        .contentShape(.rect)
        .onHover { inside in
            reached = inside
            if !inside { hint = nil }
        }
        .animation(.settle, value: reached)
    }
}

private struct StripControls: View {
    let session: Session
    let settings: AppSettings
    @Binding var hint: LocalizedStringKey?

    var body: some View {
        HStack(spacing: 0) {
            StripButton(icon: "doc.on.clipboard", name: "Type clipboard", hint: $hint, action: session.typeClipboard)
            StripButton(icon: nil, keys: "⌃⌥⌦", name: "Send ⌃⌥⌦", hint: $hint) {
                session.control?.chord(["ControlLeft", "AltLeft", "Delete"])
            }
            StripButton(
                icon: session.isMeasuring ? "stop.fill" : "stopwatch",
                name: session.isMeasuring ? "Stop measuring" : "Measure delay", hint: $hint
            ) {
                session.isMeasuring ? session.dismissDelayTest() : session.measureDelay()
            }
            StripButton(
                icon: "speedometer", name: settings.showStats ? "Hide performance" : "Show performance",
                isOn: settings.showStats, hint: $hint
            ) {
                // A finished measurement sits where the numbers go, so clear it first.
                session.dismissDelayTest()
                settings.showStats.toggle()
            }
            StripButton(icon: "eject", name: "Disconnect", hint: $hint) { session.disconnect() }
        }
    }
}

private struct StripButton: View {
    let icon: String?
    var keys = ""
    let name: LocalizedStringKey
    var isOn = false
    @Binding var hint: LocalizedStringKey?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Group {
                if let icon { Image(systemName: icon) } else { Text(verbatim: keys) }
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(isOn ? Color.clay : .white.opacity(hovering ? 1 : 0.6))
            .frame(width: icon == nil ? 46 : 30, height: ControlStrip.height)
            .contentShape(.rect)
            .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(PressIn())
        .accessibilityLabel(name)
        .onHover { inside in
            hovering = inside
            if inside { hint = name } else if hint == name { hint = nil }
        }
        .onChange(of: name) { if hovering { hint = name } }
    }
}

private struct PressIn: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.settle, value: configuration.isPressed)
    }
}

private struct ProgressLine: View {
    let progress: Double

    var body: some View {
        Color.clay
            .frame(height: 2)
            .scaleEffect(x: progress, anchor: .leading)
            .animation(.settle, value: progress)
            .accessibilityHidden(true)
    }
}

/// One gray line: what the control under the pointer does, an AI at work, a delay result, live numbers, or where you are.
struct StatusLine: View {
    let session: Session
    let settings: AppSettings
    let mcp: MCPHost
    let hint: LocalizedStringKey?

    var body: some View {
        Group {
            if let hint {
                Text(hint).foregroundStyle(.white.opacity(0.85))
            } else if mcp.inUse {
                HStack(spacing: 7) {
                    Circle().fill(Color.clay).frame(width: 6, height: 6)
                    Text("AI in control").foregroundStyle(.white.opacity(0.85))
                }
            } else if let test = session.delayTest {
                DelayLine(test: test)
            } else if settings.showStats {
                StatsLine(stats: session.stats)
            } else {
                PlaceLine(host: session.host, isCaptured: settings.isCaptured)
            }
        }
        .font(.meta)
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(.white.opacity(0.6))
        .allowsHitTesting(false)
    }
}

private struct PlaceLine: View {
    let host: String
    let isCaptured: Bool

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Text(isCaptured ? "\(host) · ⌃⌥esc to release" : "\(host) · click to control")
            Text(host)
        }
    }
}

private struct StatsLine: View {
    let stats: Session.Stats

    var body: some View {
        let rate = Text("\(stats.fps) fps")
        ViewThatFits(in: .horizontal) {
            Text("\(rate) · \(stats.megabits, format: one) Mbit/s · decode \(ms(stats.decode)) · to screen \(ms(stats.glass)) · round trip \(ms(stats.roundTrip)) ms")
            Text("\(rate) · to screen \(ms(stats.glass)) · round trip \(ms(stats.roundTrip)) ms")
            rate
        }
    }

    private func ms(_ value: Double?) -> String { value?.formatted(one) ?? "–" }
    private var one: FloatingPointFormatStyle<Double> { .number.precision(.fractionLength(1)) }
}

private struct DelayLine: View {
    let test: Session.DelayTest

    var body: some View {
        switch test {
        case .running:
            Text("Measuring delay")
        case .needsAbsoluteMouse:
            ViewThatFits(in: .horizontal) {
                Text("Set the KVM's mouse to absolute mode first")
                Text("Needs absolute mouse")
            }
        case .done(let report, let toScreen):
            if report.samples.count >= 5, let median = report.percentile(0.5), let slow = report.percentile(0.95) {
                let total = Text("\(median + (toScreen ?? 0), format: one) ms").foregroundStyle(.white)
                ViewThatFits(in: .horizontal) {
                    if let toScreen {
                        Text("\(total) input to screen · KVM and network \(median, format: one) · this Mac \(toScreen, format: one) · slowest 5% \(slow + toScreen, format: one)")
                    }
                    Text("\(total) input to screen")
                    total
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    Text("Couldn't see the pointer. Try a plain, still screen.")
                    Text("Couldn't see the pointer")
                }
            }
        }
    }

    private var one: FloatingPointFormatStyle<Double> { .number.precision(.fractionLength(1)) }
}

/// Says why there is no picture, when there isn't one.
struct VideoStatus: View {
    let session: Session

    var body: some View {
        if session.device.hasSignal == false {
            message("No signal", "Nothing is coming in over HDMI")
        } else if session.stalled {
            VStack(spacing: 24) {
                message("No video", "The KVM may be in WebRTC mode")
                Button(action: session.switchToDirect) { Text("Switch to Direct").padding(.horizontal, 20) }
                    .buttonStyle(ClayButton())
                    .help("Ends any WebRTC (Native) session on this KVM")
            }
        } else if !session.videoOnline {
            message("Starting video", nil)
        }
    }

    private func message(_ title: LocalizedStringKey, _ context: LocalizedStringKey?) -> some View {
        VStack(spacing: 8) {
            Text(title).font(.headline34).foregroundStyle(.white)
            if let context { Text(context).font(.meta).foregroundStyle(.white.opacity(0.6)) }
        }
    }
}
