import Darwin
import Foundation
import Network

/// Watches the extension's own default path, which bypasses the tunnel. Start it
/// before Core so its first path is the one Core dials on; once armed, it calls
/// `onRestart` on its private queue after the physical network has settled on a
/// different interface, address or gateway.
final class PathChangeMonitor: @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "net.yuandev.onexray.tunnel.path")
    // Everything below is confined to `queue`.
    private var policy: PathChangePolicy
    private var path: NWPath?
    private var onRestart: (@Sendable () -> Void)?
    private var timer: DispatchSourceTimer?
    private var cancelled = false

    init(policy: PathChangePolicy = PathChangePolicy()) {
        self.policy = policy
    }

    func start() {
        monitor.pathUpdateHandler = { [weak self] path in self?.handle(path) }
        monitor.start(queue: queue)
    }

    /// Changes seen before arming are kept and decided once Core runs.
    func arm(onRestart: @escaping @Sendable () -> Void) {
        queue.async {
            self.onRestart = onRestart
            self.drain()
        }
    }

    func cancel() {
        monitor.cancel()
        queue.async {
            self.cancelled = true
            self.onRestart = nil
            self.timer?.cancel()
            self.timer = nil
        }
    }

    /// Keeps counting while the device sleeps, so the restart limits are wall-time limits.
    private static func now() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
    }

    private func handle(_ path: NWPath) {
        guard !cancelled else { return }
        self.path = path
        let snapshot = Self.snapshot(path)
        YGLog("path update \(path.status) \(snapshot?.interface ?? "offline")")
        policy.update(snapshot, now: Self.now())
        drain()
    }

    private func drain() {
        guard !cancelled, let onRestart else { return }
        if policy.tick(now: Self.now(), current: path.flatMap(Self.snapshot)) {
            YGLog("path changed, restarting Core")
            onRestart()
        }
        timer?.cancel()
        timer = nil
        guard let due = policy.nextDue else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        // Uptime timers pause during sleep and ignore clock changes; waking at most every
        // 5 s of uptime lets drain() catch a deadline that passed while the device slept.
        timer.schedule(deadline: .now() + min(max(0, due - Self.now()), 5), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.drain() }
        timer.resume()
        self.timer = timer
    }

    /// The tunnel interface is `.other` and is skipped; `availableInterfaces` is in
    /// preference order, so the first physical one carries the Core's connections.
    static func snapshot(_ path: NWPath) -> PathSnapshot? {
        let physical: [NWInterface.InterfaceType] = [.wifi, .cellular, .wiredEthernet]
        guard path.status == .satisfied,
              let interface = path.availableInterfaces.first(where: { physical.contains($0.type) }) else {
            return nil
        }
        let gateways = path.gateways.compactMap { endpoint -> String? in
            guard case let .hostPort(host, _) = endpoint, case let .ipv4(address) = host else { return nil }
            return "\(address)"
        }
        let addresses = addresses(of: interface.name)
        return PathSnapshot(
            interface: "\(interface.type):\(interface.name)",
            ipv4: addresses.ipv4,
            gateways: gateways,
            ipv6Prefixes: addresses.ipv6Prefixes
        )
    }

    /// IPv4 addresses and global unicast IPv6 /64 prefixes of one interface.
    private static func addresses(of name: String) -> (ipv4: [String], ipv6Prefixes: [String]) {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return ([], []) }
        defer { freeifaddrs(head) }
        var ipv4: [String] = []
        var prefixes: [String] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let address = entry.pointee.ifa_addr,
                  String(cString: entry.pointee.ifa_name) == name else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count),
                               nil, 0, NI_NUMERICHOST) == 0 {
                    let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                    ipv4.append(String(decoding: bytes, as: UTF8.self))
                }
            case AF_INET6:
                let bytes = address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                    withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) }
                }
                if let prefix = PathSnapshot.globalPrefix64(bytes) { prefixes.append(prefix) }
            default:
                continue
            }
        }
        return (ipv4, prefixes)
    }
}
