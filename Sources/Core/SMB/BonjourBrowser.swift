import Darwin
import Foundation

struct DiscoveredSMBHost: Identifiable, Hashable {
    var id: String { "\(name)|\(host)|\(port)" }
    let name: String
    let host: String
    let port: Int
}

@MainActor
final class BonjourSMBBrowser: NSObject, ObservableObject {
    @Published private(set) var hosts: [DiscoveredSMBHost] = []
    @Published private(set) var isSearching = false

    private let browser = NetServiceBrowser()
    private var resolvingServices: [NetService] = []

    override init() {
        super.init()
        browser.delegate = self
    }

    func start() {
        stop()
        hosts = []
        isSearching = true
        browser.searchForServices(ofType: "_smb._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
        for svc in resolvingServices {
            svc.stop()
            svc.delegate = nil
        }
        resolvingServices.removeAll()
        isSearching = false
    }

    private func extractIPAddress(from addresses: [Data]) -> String? {
        var ipv6Fallback: String?
        for data in addresses {
            let result: (String?, Bool) = data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return (nil, false) }
                let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
                if family == UInt8(AF_INET) {
                    var addr = base.assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    if inet_ntop(AF_INET, &addr, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                        return (String(cString: buffer), true)
                    }
                } else if family == UInt8(AF_INET6) {
                    var addr = base.assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                    var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &addr, &buffer, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        let ip = String(cString: buffer)
                        if !ip.hasPrefix("fe80") {
                            return (ip, false)
                        }
                    }
                }
                return (nil, false)
            }
            if let ip = result.0 {
                if result.1 { return ip }
                if ipv6Fallback == nil { ipv6Fallback = ip }
            }
        }
        return ipv6Fallback
    }
}

extension BonjourSMBBrowser: NetServiceBrowserDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        Task { @MainActor in
            service.delegate = self
            resolvingServices.append(service)
            service.resolve(withTimeout: 5.0)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        Task { @MainActor in
            hosts.removeAll { $0.name == service.name }
        }
    }

    nonisolated func netServiceBrowserDidStopSearch(_ browser: NetServiceBrowser) {
        Task { @MainActor in
            isSearching = false
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        Task { @MainActor in
            isSearching = false
        }
    }
}

extension BonjourSMBBrowser: NetServiceDelegate {
    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        let name = sender.name
        let hostName = sender.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let port = sender.port > 0 ? sender.port : 445
        let addresses = sender.addresses ?? []

        Task { @MainActor in
            let resolvedHost = extractIPAddress(from: addresses) ?? hostName ?? name
            let entry = DiscoveredSMBHost(name: name, host: resolvedHost, port: port)
            if !hosts.contains(entry) {
                hosts.append(entry)
                hosts.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
    }
}
