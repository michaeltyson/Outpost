// FILE: OutpostRouteDiscovery.swift
// Purpose: Discovers Wi-Fi-local Outpost relays without trusting Bonjour metadata.
// Layer: Service support
// Exports: OutpostRouteDiscovery
// Depends on: Foundation, Network, Darwin

import Darwin
import Foundation
import Network

@MainActor
final class OutpostRouteDiscovery {
    private static let serviceType = "_outpost._tcp"
    private static let resolutionTimeoutNanoseconds: UInt64 = 2_000_000_000

    private var refreshTask: Task<Void, Never>?
    private var browser: NWBrowser?
    private var pathMonitor: NWPathMonitor?
    private var knownResults: Set<NWBrowser.Result> = []
    private var probes: [NWEndpoint: NWConnection] = [:]
    private var attemptedServices: Set<NWEndpoint> = []
    private var candidatesByService: [NWEndpoint: NWEndpoint] = [:]
    var onWiFiUnavailable: (() -> Void)?
    private var onChange: (([NWEndpoint]) -> Void)?
    private var generation: UInt = 0

    func start(onChange: @escaping ([NWEndpoint]) -> Void) {
        stop()
        self.onChange = onChange
        let generation = self.generation
        // A service can keep its name across DHCP changes. Refresh the mapping
        // even when the browser has no add/remove event to deliver.
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, self.generation == generation else { return }
                attemptedServices.removeAll()
                startNextProbe(generation: generation)
            }
        }

        let browseParameters = NWParameters.tcp
        browseParameters.requiredInterfaceType = .wifi
        browseParameters.includePeerToPeer = false

        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(type: Self.serviceType, domain: "local."),
            using: browseParameters
        )
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.replaceServices(with: results, generation: generation)
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            guard case .failed = state else { return }
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.removeAllServices(generation: generation)
            }
        }
        self.browser = browser
        browser.start(queue: .main)

        let pathMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.wifiPathChanged(path, generation: generation)
            }
        }
        self.pathMonitor = pathMonitor
        pathMonitor.start(queue: .main)
    }

    func stop() {
        generation &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        browser?.cancel()
        browser = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        knownResults.removeAll()
        probes.values.forEach { $0.cancel() }
        probes.removeAll()
        attemptedServices.removeAll()
        candidatesByService.removeAll()
        onChange = nil
    }

    /// Parameters for the direct route WebSocket. The socket connects to `/v1/route`.
    /// The transport owner verifies the ready connection's path and resolved endpoint
    /// before sending route preflight data.
    /// TLS, when required by the configured relay policy, must be added by that policy
    /// owner; these parameters deliberately never relax TLS validation.
    nonisolated static func parameters(remote: Bool = false) -> NWParameters {
        let parameters = NWParameters.tcp
        if !remote { parameters.requiredInterfaceType = .wifi }
        parameters.includePeerToPeer = false
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = codexWebSocketMaximumMessageSizeBytes
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        return parameters
    }

    nonisolated static func resolutionParameters() -> NWParameters {
        let parameters = NWParameters.udp
        parameters.requiredInterfaceType = .wifi
        parameters.includePeerToPeer = false
        return parameters
    }
}

private extension OutpostRouteDiscovery {
    func replaceServices(with results: Set<NWBrowser.Result>, generation: UInt) {
        guard self.generation == generation else { return }
        knownResults = results
        let endpoints = Set(results.map(\.endpoint))
        attemptedServices.formIntersection(endpoints)

        for endpoint in probes.keys where !endpoints.contains(endpoint) {
            probes.removeValue(forKey: endpoint)?.cancel()
            candidatesByService.removeValue(forKey: endpoint)
        }
        candidatesByService = candidatesByService.filter { endpoints.contains($0.key) }
        startNextProbe(generation: generation)
        publish()
    }

    func startNextProbe(generation: UInt) {
        guard self.generation == generation, probes.isEmpty else { return }
        let result = knownResults
            .filter { !attemptedServices.contains($0.endpoint) }
            .sorted { $0.endpoint.debugDescription < $1.endpoint.debugDescription }
            .first
        guard let result else { return }
        attemptedServices.insert(result.endpoint)
        probe(result, generation: generation)
    }

    func probe(_ result: NWBrowser.Result, generation: UInt) {
        guard self.generation == generation, probes.isEmpty else { return }
        guard case .service(_, _, _, let advertisedInterface) = result.endpoint,
              let wifiInterface = advertisedInterface ?? result.interfaces.first(where: { $0.type == .wifi }),
              wifiInterface.type == .wifi else {
            startNextProbe(generation: generation)
            return
        }

        // A UDP connection resolves the Bonjour service without opening an untrusted
        // TCP socket. No content is ever sent through this resolution-only connection.
        let parameters = Self.resolutionParameters()
        if case .bonjour(let txt) = result.metadata,
           case .string(let family) = txt.getEntry(for: "af"),
           let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options {
            if family == "4" { ip.version = .v4 }
            if family == "6" { ip.version = .v6 }
        }
        parameters.requiredInterface = wifiInterface
        parameters.includePeerToPeer = false
        let connection = NWConnection(to: result.endpoint, using: parameters)
        let service = result.endpoint

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            Task { @MainActor [weak self, weak connection] in
                guard let self, self.generation == generation,
                      let connection, self.probes[service] === connection else { return }
                switch state {
                case .ready:
                    self.refreshCandidate(for: service, connection: connection)
                    self.finishProbe(for: service, connection: connection, generation: generation)
                case .failed, .cancelled:
                    self.candidatesByService.removeValue(forKey: service)
                    self.publish()
                    self.finishProbe(for: service, connection: connection, generation: generation)
                default:
                    break
                }
            }
        }
        connection.pathUpdateHandler = { [weak self, weak connection] _ in
            Task { @MainActor [weak self, weak connection] in
                guard let self, self.generation == generation,
                      let connection, self.probes[service] === connection else { return }
                self.refreshCandidate(for: service, connection: connection)
            }
        }
        probes[service] = connection
        connection.start(queue: .main)
        Task { @MainActor [weak self, weak connection] in
            try? await Task.sleep(nanoseconds: Self.resolutionTimeoutNanoseconds)
            guard let self, self.generation == generation,
                  let connection, self.probes[service] === connection else { return }
            self.candidatesByService.removeValue(forKey: service)
            self.publish()
            self.finishProbe(for: service, connection: connection, generation: generation)
        }
    }

    func finishProbe(for service: NWEndpoint, connection: NWConnection, generation: UInt) {
        guard self.generation == generation, probes[service] === connection else { return }
        probes.removeValue(forKey: service)
        connection.stateUpdateHandler = nil
        connection.pathUpdateHandler = nil
        connection.cancel()
        startNextProbe(generation: generation)
    }

    func refreshCandidate(for service: NWEndpoint, connection: NWConnection) {
        guard connection.state == .ready,
              let path = connection.currentPath,
              path.status == .satisfied,
              path.usesInterfaceType(.wifi),
              let remote = path.remoteEndpoint,
              let candidate = Self.verifiedCandidate(
                  remote,
                  wifiInterfaces: path.availableInterfaces.filter { $0.type == .wifi },
                  records: Self.interfaceRecords()
              ) else {
            candidatesByService.removeValue(forKey: service)
            publish()
            return
        }
        candidatesByService[service] = candidate
        publish()
    }

    func removeAllServices(generation: UInt) {
        guard self.generation == generation else { return }
        probes.values.forEach { $0.cancel() }
        probes.removeAll()
        attemptedServices.removeAll()
        candidatesByService.removeAll()
        publish()
    }

    func wifiPathChanged(_ path: NWPath, generation: UInt) {
        guard self.generation == generation else { return }
        guard path.status == .satisfied, path.usesInterfaceType(.wifi) else {
            onWiFiUnavailable?()
            probes.values.forEach { $0.cancel() }
            probes.removeAll()
            attemptedServices.removeAll()
            candidatesByService.removeAll()
            publish()
            return
        }
        attemptedServices.removeAll()
        replaceServices(with: knownResults, generation: generation)
        for (service, connection) in probes {
            refreshCandidate(for: service, connection: connection)
        }
    }

    func publish() {
        let endpoints = Array(Set(candidatesByService.values)).sorted {
            $0.debugDescription < $1.debugDescription
        }
        onChange?(endpoints)
    }
}

extension OutpostRouteDiscovery {
    struct InterfaceRecord: Equatable {
        let name: String
        let address: Data
        let netmask: Data
    }

    static func verifiedCandidate(
        _ endpoint: NWEndpoint,
        wifiInterfaces: [NWInterface],
        records: [InterfaceRecord]
    ) -> NWEndpoint? {
        guard case .hostPort(let host, let port) = endpoint else { return nil }

        let address: Data
        let addressInterface: NWInterface?
        switch host {
        case .ipv4(let value):
            guard !value.isLoopback, !value.isMulticast else { return nil }
            address = value.rawValue
            addressInterface = value.interface
        case .ipv6(let value):
            guard !value.isAny, !value.isLoopback, !value.isMulticast else { return nil }
            address = value.rawValue
            addressInterface = value.interface
        case .name:
            return nil
        @unknown default:
            return nil
        }

        let allowedNames = Set(wifiInterfaces.map(\.name))
        guard !allowedNames.isEmpty else { return nil }
        if let addressInterface, !allowedNames.contains(addressInterface.name) {
            return nil
        }
        guard let matchedName = matchingInterfaceName(
            address: address,
            requiredInterfaceName: addressInterface?.name,
            allowedInterfaceNames: allowedNames,
            records: records
        ), let interface = wifiInterfaces.first(where: { $0.name == matchedName }) else {
            return nil
        }

        if address.count == MemoryLayout<in6_addr>.size,
           let scoped = IPv6Address(address, interface) {
            return .hostPort(host: .ipv6(scoped), port: port)
        }
        if address.count == MemoryLayout<in_addr>.size,
           let scoped = IPv4Address(address, interface) {
            return .hostPort(host: .ipv4(scoped), port: port)
        }
        return nil
    }

    static func matchingInterfaceName(
        address: Data,
        requiredInterfaceName: String?,
        allowedInterfaceNames: Set<String>,
        records: [InterfaceRecord]
    ) -> String? {
        records.first { record in
            allowedInterfaceNames.contains(record.name)
                && (requiredInterfaceName == nil || requiredInterfaceName == record.name)
                && record.address.count == address.count
                && record.netmask.count == address.count
                && zip(zip(address, record.address), record.netmask).allSatisfy {
                    (($0.0.0 ^ $0.0.1) & $0.1) == 0
                }
        }?.name
    }

    static func interfaceRecords() -> [InterfaceRecord] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }

        var records: [InterfaceRecord] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor?.pointee {
            defer { cursor = entry.ifa_next }
            guard let socketAddress = entry.ifa_addr,
                  let netmask = entry.ifa_netmask,
                  entry.ifa_flags & UInt32(IFF_UP) != 0,
                  entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = addressData(socketAddress),
                  let mask = addressData(netmask),
                  address.count == mask.count else {
                continue
            }
            records.append(InterfaceRecord(
                name: String(cString: entry.ifa_name),
                address: address,
                netmask: mask
            ))
        }
        return records
    }

    static func addressData(_ address: UnsafePointer<sockaddr>) -> Data? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET:
            var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            return Data(bytes: &value, count: MemoryLayout<in_addr>.size)
        case AF_INET6:
            var value = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
            return Data(bytes: &value, count: MemoryLayout<in6_addr>.size)
        default:
            return nil
        }
    }
}
