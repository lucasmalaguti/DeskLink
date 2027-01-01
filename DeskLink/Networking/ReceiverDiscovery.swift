import Foundation
import Network

struct DiscoveredReceiver: Identifiable {
    let id: String
    let name: String
    let endpoints: [NWEndpoint]
    let interface: NWInterface?
    let routeDescription: String
    let pairingIdentity: String

    var interfaceName: String? { interface?.name }
    /// The computer name, without the prefix which identifies the service.
    var displayName: String { name.hasPrefix("DeskLink – ") ? String(name.dropFirst(11)) : name }
    /// The network both Macs share. Direct Wi-Fi between them stays an explicit choice.
    var isSharedWiFi: Bool { interface?.type == .wifi && interface?.name != "awdl0" }
    var isWiFi: Bool { interface?.type == .wifi || interface?.name == "awdl0" }
}

final class ReceiverDiscovery: ObservableObject {
    @Published private(set) var receivers: [DiscoveredReceiver] = []
    @Published private(set) var errorMessage: String?
    /// When a route last came or went: right after that, one may still be missing.
    private(set) var lastChange = -TimeInterval.infinity

    private var browser: NWBrowser?
    private let recovery = BonjourRecovery()
    private var lastLoggedSummary = ""

    func start() {
        guard browser == nil, !recovery.isPending else { return }

        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(
            type: AppConstants.bonjourType,
            domain: nil
        )
        let browser = NWBrowser(for: descriptor, using: NetworkSupport.tcpParameters())
        self.browser = browser

        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            switch state {
            case .ready:
                self.recovery.cancel()
                DeskLinkLogger.shared.info("Bonjour discovery ready.")
                self.errorMessage = nil
            case .waiting(let error):
                let message = "Waiting for the network: \(error.localizedDescription)"
                DeskLinkLogger.shared.warning(message)
                self.errorMessage = message
            case .failed(let error):
                self.handleBrowserFailure(error)
            case .cancelled:
                self.handleBrowserFailure(.posix(.ECANCELED))
            default:
                break
            }
        }

        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser else { return }
            let discovered = results.flatMap { result -> [DiscoveredReceiver] in
                let txtRecord: NWTXTRecord?
                if case .bonjour(let record) = result.metadata {
                    txtRecord = record
                } else {
                    txtRecord = nil
                }

                let name: String
                let endpointInterface: NWInterface?
                let serviceIdentity: (name: String, type: String, domain: String)?
                switch result.endpoint {
                case .service(let serviceName, let type, let domain, let interface):
                    name = serviceName
                    endpointInterface = interface
                    serviceIdentity = (serviceName, type, domain)
                default:
                    name = result.endpoint.debugDescription
                    endpointInterface = nil
                    serviceIdentity = nil
                }

                let interfaces: [NWInterface?]
                if result.interfaces.isEmpty {
                    interfaces = [endpointInterface]
                } else {
                    interfaces = result.interfaces.map(Optional.some)
                }

                return interfaces.map { interface in
                    let scopedEndpoint: NWEndpoint
                    if let serviceIdentity {
                        scopedEndpoint = .service(
                            name: serviceIdentity.name,
                            type: serviceIdentity.type,
                            domain: serviceIdentity.domain,
                            interface: interface
                        )
                    } else {
                        scopedEndpoint = result.endpoint
                    }
                    let endpoints: [NWEndpoint]
                    if let interface, NetworkSupport.isThunderbolt(interface) {
                        endpoints = NetworkSupport.bridgeEndpoints(from: txtRecord, interfaceName: interface.name,
                                                                   service: scopedEndpoint)
                    } else {
                        endpoints = [NetworkSupport.directEndpoint(from: txtRecord, interface: interface) ?? scopedEndpoint]
                    }
                    return DiscoveredReceiver(
                        id: "\(scopedEndpoint.debugDescription)#\(interface?.name ?? "auto")",
                        name: name,
                        endpoints: endpoints,
                        interface: interface,
                        routeDescription: NetworkSupport.interfaceDescription(interface),
                        pairingIdentity: txtRecord?["receiverID"] ?? name
                    )
                }
            }

            let unique = Dictionary(
                discovered.map { ($0.id, $0) },
                uniquingKeysWith: { first, _ in first }
            )
            let receivers = unique.values.sorted {
                let firstPriority = NetworkSupport.interfacePriority($0.interface)
                let secondPriority = NetworkSupport.interfacePriority($1.interface)
                if firstPriority != secondPriority {
                    return firstPriority < secondPriority
                }
                if $0.name != $1.name {
                    return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                }
                return $0.routeDescription < $1.routeDescription
            }

            let summary = receivers
                .map { "\($0.name) via \($0.routeDescription)" }
                .joined(separator: "; ")
            if summary != self.lastLoggedSummary {
                self.lastLoggedSummary = summary
                self.lastChange = ProcessInfo.processInfo.systemUptime
                DeskLinkLogger.shared.info(
                    summary.isEmpty
                    ? "Discovery: no main Mac found."
                    : "Discovery: \(summary)."
                )
            }

            self.receivers = receivers
        }

        browser.start(queue: .main)
    }

    func handleBrowserFailure(_ error: NWError) {
        guard browser != nil else { return }
        detachBrowser()
        if BonjourRecovery.isTransient(error) {
            let delay = recovery.schedule { [weak self] in self?.start() }
            errorMessage = "The search was interrupted. Trying again in \(delay) s."
            DeskLinkLogger.shared.warning("Discovery unavailable: \(error.localizedDescription). \(errorMessage ?? "")")
        } else {
            errorMessage = "The search failed: \(error.localizedDescription)"
            DeskLinkLogger.shared.error(errorMessage ?? "")
        }
    }

    func stop() {
        recovery.cancel()
        detachBrowser()
        errorMessage = nil
    }

    private func detachBrowser() {
        let old = browser
        browser = nil
        old?.cancel()
        lastLoggedSummary = ""
        receivers = []
    }
}
