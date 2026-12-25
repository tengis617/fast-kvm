import Network
import Observation

/// Finds GL.iNet devices announcing themselves over Bonjour.
@MainActor @Observable
final class Discovery {
    private(set) var found: String?
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjour(type: "_glinet._tcp", domain: nil), using: .tcp)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> String? in
                if case .service(let name, _, _, _) = result.endpoint { return name }
                return nil
            }
            // GL.iNet KVMs are named GL-RM…; routers use the same service type.
            let kvm = names.sorted().first { $0.uppercased().hasPrefix("GL-RM") }
            MainActor.assumeIsolated { self?.found = kvm }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }
}
