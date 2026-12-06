import Foundation
import XCTest

/// Drives the policy like PathChangeMonitor: callbacks feed `update`, timers call
/// `tick` with the path as it reads at that moment.
private struct PathHarness {
    var policy = PathChangePolicy()
    var path: PathSnapshot?

    /// A path callback.
    mutating func callback(_ snapshot: PathSnapshot?, at now: Double) {
        path = snapshot
        policy.update(snapshot, now: now)
    }

    /// Runs every due timer up to `until` and returns the restart times.
    mutating func run(until: Double) -> [Double] {
        var restarts: [Double] = []
        while let due = policy.nextDue, due <= until {
            if policy.tick(now: due, current: path) { restarts.append(due) }
        }
        return restarts
    }
}

final class PathChangePolicyTests: XCTestCase {
    private let wifi = PathSnapshot(interface: "wifi:en0", ipv4: ["192.168.1.20"], gateways: ["192.168.1.1"])
    private let otherWifi = PathSnapshot(interface: "wifi:en0", ipv4: ["172.16.5.9"], gateways: ["172.16.5.1"])
    private let cellular = PathSnapshot(interface: "cellular:pdp_ip0", ipv4: ["198.51.100.7"], gateways: [])

    private func harness(starting snapshot: PathSnapshot?) -> PathHarness {
        var harness = PathHarness()
        harness.callback(snapshot, at: 0)
        return harness
    }

    func testFirstPathIsTheBaseline() {
        let h = harness(starting: wifi)
        XCTAssertNil(h.policy.nextDue)
        XCTAssertEqual(h.policy.baseline, wifi)
    }

    func testInterfaceChangeRestartsAfterSettling() {
        var h = harness(starting: wifi)
        h.callback(cellular, at: 10)
        XCTAssertFalse(h.policy.tick(now: 11.4, current: cellular))
        XCTAssertEqual(h.run(until: 60), [11.5])
        XCTAssertEqual(h.policy.baseline, cellular)
    }

    func testDuplicateCallbacksDoNotDelayTheRestart() {
        var h = harness(starting: wifi)
        h.callback(cellular, at: 10)
        h.callback(cellular, at: 11)
        XCTAssertEqual(h.run(until: 60), [11.5])
    }

    func testFlappingIsCappedByTheBurstLimit() {
        var h = harness(starting: wifi)
        var restarts: [Double] = []
        for step in 0..<20 {
            h.callback(step.isMultiple(of: 2) ? cellular : wifi, at: 10 + Double(step))
            restarts += h.run(until: 10 + Double(step) + 0.9)
        }
        // The burst began at 10, so the settled check runs at 18 although changes continue.
        XCTAssertEqual(restarts, [18])
        // The next one waits for the minimum interval after that restart.
        XCTAssertEqual(h.run(until: 100), [38])
        XCTAssertEqual(h.policy.baseline, wifi)
    }

    func testReturnToTheSameNetworkWithinTheBurstDoesNotRestart() {
        var h = harness(starting: wifi)
        h.callback(nil, at: 10)
        h.callback(cellular, at: 10.3)
        h.callback(wifi, at: 10.8)
        XCTAssertEqual(h.run(until: 60), [])
        XCTAssertEqual(h.policy.baseline, wifi)
    }

    func testOfflinePeriodWaitsForTheNextUsablePath() {
        var h = harness(starting: wifi)
        h.callback(nil, at: 10)
        XCTAssertNil(h.policy.nextDue)
        h.callback(cellular, at: 40)
        // The settle delay counts from the path that returned, not from going offline.
        XCTAssertEqual(h.run(until: 100), [41.5])
    }

    func testOfflineThenTheSameNetworkDoesNotRestart() {
        var h = harness(starting: wifi)
        h.callback(nil, at: 10)
        h.callback(wifi, at: 40)
        XCTAssertEqual(h.run(until: 100), [])
    }

    func testStartingOfflineAdoptsTheFirstPathWithoutRestart() {
        var h = harness(starting: nil)
        h.callback(wifi, at: 5)
        XCTAssertEqual(h.run(until: 60), [])
        XCTAssertEqual(h.policy.baseline, wifi)
        h.callback(cellular, at: 70)
        XCTAssertEqual(h.run(until: 100), [71.5])
    }

    func testAddressOrGatewayChangeOnTheSameInterfaceRestarts() {
        var h = harness(starting: wifi)
        h.callback(PathSnapshot(interface: "wifi:en0", ipv4: ["192.168.1.21"], gateways: ["192.168.1.1"]), at: 10)
        XCTAssertEqual(h.run(until: 20), [11.5])
        h.callback(PathSnapshot(interface: "wifi:en0", ipv4: ["192.168.1.21"], gateways: ["192.168.1.254"]), at: 40)
        XCTAssertEqual(h.run(until: 60), [41.5])
    }

    func testPathIsReadAgainWhenItSettles() {
        var h = harness(starting: cellular)
        // The join is reported before DHCP finishes; the address arrives before the settle timer.
        let joining = PathSnapshot(interface: "wifi:en0", ipv4: [], gateways: [])
        h.callback(joining, at: 10)
        h.path = wifi
        XCTAssertEqual(h.run(until: 12), [11.5])
        XCTAssertEqual(h.policy.baseline, wifi)
        // The callback for the address is a change from `joining`, but not from the baseline.
        h.callback(wifi, at: 12)
        XCTAssertEqual(h.run(until: 60), [])
    }

    func testIPv6OnlyReattachWithANewPrefixRestarts() {
        let attached = PathSnapshot(interface: "cellular:pdp_ip0", ipv4: ["192.0.0.2"], gateways: [],
                                    ipv6Prefixes: ["2001:db8:1:1::/64"])
        let reattached = PathSnapshot(interface: "cellular:pdp_ip0", ipv4: ["192.0.0.2"], gateways: [],
                                      ipv6Prefixes: ["2001:db8:2:7::/64"])
        var h = harness(starting: attached)
        h.callback(nil, at: 10)
        h.callback(reattached, at: 30)
        XCTAssertEqual(h.run(until: 60), [31.5])
    }

    func testOnly464XlatAddressesCountAsIPv6Only() {
        let prefixes = ["2001:db8:1:1::/64"]
        for xlat in ["192.0.0.1", "192.0.0.2", "192.0.0.7"] {
            XCTAssertEqual(PathSnapshot(interface: "cellular:pdp_ip0", ipv4: [xlat], gateways: [],
                                        ipv6Prefixes: prefixes).ipv6Prefixes, prefixes, xlat)
        }
        for other in ["192.0.0.8", "192.0.0.100", "192.0.1.2", "10.192.0.0"] {
            XCTAssertEqual(PathSnapshot(interface: "cellular:pdp_ip0", ipv4: [other], gateways: [],
                                        ipv6Prefixes: prefixes).ipv6Prefixes, [], other)
        }
        XCTAssertEqual(PathSnapshot(interface: "cellular:pdp_ip0", ipv4: [], gateways: [],
                                    ipv6Prefixes: prefixes).ipv6Prefixes, prefixes)
    }

    func testIPv6PrefixesAreIgnoredOnDualStackNetworks() {
        let before = PathSnapshot(interface: "wifi:en0", ipv4: ["192.168.1.20"], gateways: ["192.168.1.1"],
                                  ipv6Prefixes: ["2001:db8:1:1::/64"])
        let after = PathSnapshot(interface: "wifi:en0", ipv4: ["192.168.1.20"], gateways: ["192.168.1.1"],
                                 ipv6Prefixes: ["2001:db8:1:1::/64", "2001:db8:9:9::/64"])
        XCTAssertEqual(before, after)
        XCTAssertEqual(before, wifi)
    }

    func testOnlyGlobalIPv6AddressesGiveAPrefix() {
        func address(_ head: [UInt8]) -> [UInt8] { head + [UInt8](repeating: 0xab, count: 16 - head.count) }
        XCTAssertEqual(PathSnapshot.globalPrefix64(address([0x20, 0x01, 0x0d, 0xb8, 0x00, 0x00, 0x00, 0x01])),
                       "2001:db8:0:1::/64")
        XCTAssertEqual(PathSnapshot.globalPrefix64(address([0x3f, 0xff, 0x12, 0x34, 0xab, 0xcd, 0x00, 0x0f])),
                       "3fff:1234:abcd:f::/64")
        XCTAssertNil(PathSnapshot.globalPrefix64(address([0xfe, 0x80])))   // link-local
        XCTAssertNil(PathSnapshot.globalPrefix64(address([0xfd, 0x12])))   // unique-local
        XCTAssertNil(PathSnapshot.globalPrefix64(address([0xfc, 0x00])))   // the tunnel's fc00::1
        XCTAssertNil(PathSnapshot.globalPrefix64(address([0x00, 0x00])))   // unspecified / mapped
        XCTAssertNil(PathSnapshot.globalPrefix64([0x20, 0x01]))              // malformed length
    }

    func testGrpcOutboundsDisableRestarts() {
        func config(_ networks: [String?]) -> String {
            let outbounds = networks.map { network -> [String: Any] in
                guard let network else { return ["protocol": "freedom"] }
                return ["protocol": "vless", "streamSettings": ["network": network]]
            }
            let data = try! JSONSerialization.data(withJSONObject: ["outbounds": outbounds])
            return String(decoding: data, as: UTF8.self)
        }
        XCTAssertTrue(PathChangePolicy.allowsRestart(xrayJson: config(["xhttp", nil])))
        XCTAssertTrue(PathChangePolicy.allowsRestart(xrayJson: config(["raw", "ws", nil])))
        XCTAssertTrue(PathChangePolicy.allowsRestart(xrayJson: "{}"))
        XCTAssertFalse(PathChangePolicy.allowsRestart(xrayJson: config(["xhttp", "grpc"])))
        XCTAssertFalse(PathChangePolicy.allowsRestart(xrayJson: config(["GUN"])))
    }

    func testRestartsTooCloseTogetherAreDeferredNotDropped() {
        var h = harness(starting: wifi)
        h.callback(cellular, at: 10)
        XCTAssertEqual(h.run(until: 12), [11.5])
        h.callback(wifi, at: 15)
        XCTAssertEqual(h.run(until: 60), [31.5])
        XCTAssertEqual(h.policy.baseline, wifi)
    }

    func testDeferredRestartStillRunsWhenThePathReturned() {
        var h = harness(starting: wifi)
        h.callback(cellular, at: 10)
        XCTAssertEqual(h.run(until: 12), [11.5])
        // Wi-Fi settles at 16.5, too early for a restart; Core dials on it until 20.
        h.callback(wifi, at: 15)
        XCTAssertEqual(h.run(until: 17), [])
        h.callback(cellular, at: 20)
        XCTAssertEqual(h.run(until: 60), [31.5])
        XCTAssertEqual(h.policy.baseline, cellular)
        XCTAssertNil(h.policy.nextDue)
    }

    func testPathThatNeverSettledLeavesNothingToRestart() {
        var h = harness(starting: wifi)
        h.callback(cellular, at: 10)
        XCTAssertEqual(h.run(until: 12), [11.5])
        h.callback(wifi, at: 15)
        h.callback(cellular, at: 15.5)
        XCTAssertEqual(h.run(until: 60), [])
        XCTAssertNil(h.policy.nextDue)
    }

    func testDeferredRestartWaitsForABurstThatIsStillSettling() {
        var h = harness(starting: wifi)
        h.callback(cellular, at: 10)
        XCTAssertEqual(h.run(until: 12), [11.5])
        h.callback(wifi, at: 15)
        XCTAssertEqual(h.run(until: 17), [])
        // Deferred until 31.5, but another change at 31.0 settles at 32.5.
        h.callback(otherWifi, at: 31)
        XCTAssertEqual(h.run(until: 60), [32.5])
        XCTAssertEqual(h.policy.baseline, otherWifi)
    }

    func testRestartWindowLimit() {
        var h = harness(starting: wifi)
        var restarts: [Double] = []
        for (index, start) in [100.0, 200, 300, 400].enumerated() {
            h.callback(index.isMultiple(of: 2) ? cellular : wifi, at: start)
            restarts += h.run(until: start + 50)
        }
        XCTAssertEqual(restarts, [101.5, 201.5, 301.5])
        // The fourth change waits until the first restart leaves the 10-minute window.
        XCTAssertEqual(h.run(until: 1000), [701.5])
        XCTAssertEqual(h.policy.baseline, wifi)
    }
}

@main
enum PathChangePolicyTestRunner {
    static func main() {
        let suite = PathChangePolicyTests.defaultTestSuite
        suite.run()
        guard let result = suite.testRun, result.executionCount > 0,
              result.totalFailureCount == 0 else { exit(1) }
    }
}
