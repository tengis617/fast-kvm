import KVMCore
import SwiftUI

struct ConnectView: View {
    let session: Session
    @AppStorage("host") private var host = "glkvm.local"
    @AppStorage("user") private var user = "admin"
    @AppStorage("remember") private var remember = false
    @State private var password = ""
    @State private var code = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let request = session.trustRequest {
                TrustPage(request: request) {
                    Session.trust(request)
                    session.trustRequest = nil
                    connect()
                } cancel: {
                    session.trustRequest = nil
                }
                .transition(reduceMotion ? .identity : .move(edge: .trailing))
            } else {
                SignInPage(
                    session: session, host: $host, user: $user, password: $password, code: $code,
                    remember: $remember, connect: connect
                )
                .transition(reduceMotion ? .identity : .move(edge: .leading))
            }
        }
        .animation(.settle, value: session.trustRequest)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background { Paper() }
        .tint(.clay)
        .navigationTitle("fast-kvm")
    }

    private func connect() {
        session.connect(host: host, user: user, password: password, code: code, remember: remember)
    }
}

private struct SignInPage: View {
    let session: Session
    @Binding var host: String
    @Binding var user: String
    @Binding var password: String
    @Binding var code: String
    @Binding var remember: Bool
    let connect: () -> Void
    @State private var showMore = false
    @State private var discovery = Discovery()
    @FocusState private var passwordFocused: Bool

    private var busy: Bool { session.phase != .signedOut }
    private var badAddress: Bool { !host.isEmpty && KVMAddress(host) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            SignInHeader(
                phase: session.phase, problem: badAddress ? "That address doesn't look right." : session.error,
                found: discovery.found)
            VStack(alignment: .leading, spacing: 8) {
                TextField("Address", text: $host, prompt: Text(verbatim: "")).modifier(Placeholder("Address", shown: host.isEmpty))
                HStack(spacing: 8) {
                    SecureField("Password", text: $password, prompt: Text(verbatim: "")).focused($passwordFocused)
                        .modifier(Placeholder("Password", shown: password.isEmpty))
                    if busy {
                        Button(action: session.cancelConnect) { Image(systemName: "xmark") }
                            .buttonStyle(ClayButton(quiet: true))
                            .keyboardShortcut(.cancelAction)
                            .help("Cancel")
                            .accessibilityLabel("Cancel")
                    } else {
                        Button(action: connect) { Image(systemName: "arrow.right") }
                            .keyboardShortcut(.defaultAction)
                            .buttonStyle(ClayButton())
                            .disabled(host.isEmpty || badAddress || password.isEmpty)
                            .help("Connect")
                            .accessibilityLabel("Connect")
                    }
                }
                if showMore {
                    Group {
                        TextField("User", text: $user, prompt: Text(verbatim: "")).modifier(Placeholder("User", shown: user.isEmpty))
                        TextField("Two-factor code", text: $code, prompt: Text(verbatim: "")).modifier(Placeholder("Two-factor code", shown: code.isEmpty))
                    }
                    .disabled(busy)
                    .transition(.offset(y: -8).combined(with: .opacity))
                }
            }
            .textFieldStyle(QuietField())
            HStack {
                Toggle("Remember", isOn: $remember).toggleStyle(TickToggle())
                Spacer()
                Button(showMore ? "Less" : "More") { withAnimation(.settle) { showMore.toggle() } }
                    .buttonStyle(QuietButton())
            }
            .disabled(busy)
        }
        .frame(width: 340)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            discovery.start()
            if password.isEmpty { password = Keychain.password(for: host) ?? "" }
            passwordFocused = password.isEmpty
        }
        .onDisappear(perform: discovery.stop)
    }
}

private struct SignInHeader: View {
    let phase: Session.Phase
    let problem: String?
    let found: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(headline).font(.headline34).foregroundStyle(Color.ink)
                .accessibilityAddTraits(.isHeader)
            // Always one line tall, so nothing below it jumps.
            ZStack(alignment: .leading) {
                Text(verbatim: " ").font(.meta).accessibilityHidden(true)
                if phase != .signedOut {
                    WorkingLine()
                } else if let problem {
                    Text(problem).foregroundStyle(Color.clayText)
                } else if let found {
                    Text("\(found) is on this network").foregroundStyle(Color.softInk)
                }
            }
            .font(.meta)
        }
    }

    private var headline: LocalizedStringKey {
        switch phase {
        case .signedOut: "Connect"
        case .connecting, .live: "Connecting"
        case .awaitingApproval: "Approve on the KVM"
        }
    }
}

/// Shows a certificate this Mac hasn't trusted yet. The password goes nowhere until it is.
private struct TrustPage: View {
    let request: Session.TrustRequest
    let trust: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 10) {
                Text(request.changed ? "Certificate changed" : "New KVM")
                    .font(.headline34).foregroundStyle(Color.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(request.changed
                    ? "\(request.host) no longer shows the certificate you trusted. Unless you reset or updated it, someone may be intercepting the connection."
                    : "\(request.host) uses its own certificate. Your password hasn't been sent.")
                    .font(.system(size: 13)).foregroundStyle(Color.softInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(lines)
                .font(.meta).lineSpacing(4).foregroundStyle(Color.ink)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Fingerprint \(request.fingerprint)")
            HStack(spacing: 20) {
                if request.changed {
                    HoldButton(title: "Hold to trust", action: trust)
                } else {
                    Button(action: trust) { Text("Trust").padding(.horizontal, 20) }.buttonStyle(ClayButton())
                }
                Button("Cancel", action: cancel).buttonStyle(QuietButton()).keyboardShortcut(.cancelAction)
            }
        }
        .frame(width: 340)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    /// Two even rows, so the pairs line up and can be compared by eye.
    private var lines: String {
        let pairs = request.fingerprint.split(separator: ":")
        let half = (pairs.count + 1) / 2
        return [pairs.prefix(half), pairs.dropFirst(half)].map { $0.joined(separator: " ") }.joined(separator: "\n")
    }
}
