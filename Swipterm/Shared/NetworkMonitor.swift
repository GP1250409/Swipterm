import Foundation
import Perception
import SwiptermKit

@Perceptible
final class NetworkMonitor {
    private(set) var ports: [LinuxNetworkStatus.Port] = [] {
        didSet {
            seenFailures.formIntersection(ports.filter { $0.failure != nil }.map(\.id))
            let recovered = ports.filter { $0.isForwarded && $0.failure == nil && seenPorts.contains($0.id) }.map(\.id)
            if !recovered.isEmpty {
                seenPorts.subtract(recovered)
                if let containerID {
                    store.clearSeen(recovered, in: containerID)
                }
            }
        }
    }

    private var seenPorts: Set<LinuxPort> = []
    private var seenFailures: Set<LinuxPort> = []

    @PerceptionIgnored private let store: PortForwardingStore
    @PerceptionIgnored private var runtime: LinuxRuntime?
    @PerceptionIgnored private var containerID: String?

    init(store: PortForwardingStore) {
        self.store = store
    }

    var hasNewPorts: Bool {
        ports.contains(where: isNew)
    }

    func isNew(_ port: LinuxNetworkStatus.Port) -> Bool {
        if port.failure != nil {
            return !seenFailures.contains(port.id) && !seenPorts.contains(port.id)
        }
        guard !port.isForwarded, !seenPorts.contains(port.id) else {
            return false
        }
        return port.processes.contains { $0.isSession || $0.isUnspecified }
    }

    func attach(_ runtime: LinuxRuntime?, containerID: String?) {
        guard runtime !== self.runtime else { return }
        self.runtime = runtime
        self.containerID = containerID
        seenPorts = containerID.map(store.seenPorts(in:)) ?? []
        seenFailures = []
        guard let runtime else {
            ports = []
            return
        }
        runtime.observeNetworkStatus { [weak runtime] in
            Task { @MainActor in
                guard let runtime, runtime === self.runtime else { return }
                self.ports = runtime.networkStatus.ports
            }
        }
        ports = runtime.networkStatus.ports
    }

    @discardableResult
    func setForwarding(_ port: LinuxPort, enabled: Bool) -> LinuxNetworkStatus.Binding.State? {
        guard let runtime, let containerID else { return nil }
        runtime.setForwarding(port, enabled: enabled)
        ports = runtime.networkStatus.ports
        if enabled, let failure = ports.first(where: { $0.id == port })?.failure {
            runtime.setForwarding(port, enabled: false)
            ports = runtime.networkStatus.ports
            return failure
        }
        if enabled {
            seenPorts.remove(port)
        } else {
            seenPorts.insert(port)
        }
        store.setForwarding(enabled, for: port, in: containerID)
        return nil
    }

    func markSeen() {
        let unseen = ports.filter(isNew)
        guard !unseen.isEmpty else { return }
        let ids = unseen.map(\.id)
        seenFailures.formUnion(unseen.filter { $0.failure != nil }.map(\.id))
        seenPorts.formUnion(ids)
        if let containerID {
            store.markSeen(ids, in: containerID)
        }
    }

    func isAvailable(_ port: LinuxPort) -> Bool {
        ports.contains { $0.id == port && $0.bindings.contains { $0.state == .bound } } || Self.canBind(port)
    }

    private static func canBind(_ port: LinuxPort) -> Bool {
        let type = port.transportProtocol == .tcp ? SOCK_STREAM : SOCK_DGRAM
        return [AF_INET, AF_INET6].allSatisfy { family in
            let descriptor = socket(family, type, 0)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            if family == AF_INET {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.number.bigEndian
                return withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                } == 0
            }
            var only: Int32 = 1
            setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.number.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            } == 0
        }
    }
}

extension LinuxNetworkStatus.Port {
    var failure: LinuxNetworkStatus.Binding.State? {
        guard isForwarded else { return nil }
        return bindings.lazy.map(\.state).first { $0 != .bound && $0 != .pending }
    }
}

private extension LinuxNetworkStatus.Process {
    var isUnspecified: Bool {
        address == "0.0.0.0" || address == "::"
    }
}
