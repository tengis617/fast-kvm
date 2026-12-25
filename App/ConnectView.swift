import SwiftUI

struct ConnectView: View {
    let session: Session
    @AppStorage("host") private var host = "glkvm.local"
    @AppStorage("user") private var user = "admin"
    @AppStorage("remember") private var remember = false
    @State private var password = ""
    @State private var code = ""
    @State private var showMore = false
    @State private var discovery = Discovery()
    @FocusState private var passwordFocused: Bool

    private var busy: Bool { session.phase != .signedOut }

    var body: some View {
        @Bindable var session = session
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 6) {
                Text(headline).font(.system(size: 34, weight: .bold))
                Text(session.error ?? discovery.found.map { "\($0) is on this network" } ?? " ")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(session.error == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.clay))
            }
            VStack(alignment: .leading, spacing: 10) {
                TextField("Address", text: $host)
                SecureField("Password", text: $password).focused($passwordFocused)
                if showMore {
                    TextField("User", text: $user)
                    TextField("Two-factor code", text: $code)
                }
            }
            .textFieldStyle(QuietField())
            .disabled(busy)
            HStack(spacing: 16) {
                if busy {
                    Button("Cancel", action: session.cancelConnect).keyboardShortcut(.cancelAction)
                } else {
                    Button("Connect", action: connect)
                        .keyboardShortcut(.defaultAction)
                        .disabled(host.isEmpty || password.isEmpty)
                }
                Toggle("Remember", isOn: $remember).toggleStyle(.checkbox).disabled(busy)
                Spacer()
                Button(showMore ? "Less" : "More") { showMore.toggle() }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            }
            .controlSize(.large)
        }
        .tint(.clay)
        .frame(width: 340)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .navigationTitle("Perihelion")
        .onAppear {
            discovery.start()
            password = Keychain.password(for: host) ?? ""
            passwordFocused = password.isEmpty
        }
        .onDisappear(perform: discovery.stop)
        .alert(
            session.trustRequest?.changed == true ? "The certificate changed" : "Trust this KVM?",
            isPresented: Binding(get: { session.trustRequest != nil }, set: { if !$0 { session.trustRequest = nil } }),
            presenting: session.trustRequest
        ) { request in
            Button("Trust", role: request.changed ? .destructive : nil) {
                Session.trust(request)
                connect()
            }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text(request.changed
                ? "\(request.host) no longer shows the certificate you trusted. Unless you reset or updated it, someone may be intercepting the connection.\n\n\(request.fingerprint)"
                : "\(request.host) uses its own certificate. Your password hasn't been sent.\n\n\(request.fingerprint)")
        }
    }

    private var headline: LocalizedStringKey {
        switch session.phase {
        case .signedOut: "Connect"
        case .connecting: "Connecting"
        case .awaitingApproval: "Approve on the KVM"
        case .live: ""
        }
    }

    private func connect() {
        session.connect(host: host, user: user, password: password, code: code, remember: remember)
    }
}

private struct QuietField: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .textFieldStyle(.plain)
            .font(.system(size: 14))
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 9))
    }
}

extension Color {
    static let clay = Color(red: 0.79, green: 0.42, blue: 0.28)
}
