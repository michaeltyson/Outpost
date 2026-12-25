import Foundation
import Network
import XCTest
@testable import Outpost

@MainActor
final class OutpostRouteDiscoveryTests: XCTestCase {
    func testDirectUpgradeBackoffIsBoundedAndSpecificToTheMac() {
        var now = ContinuousClock.now
        var previous: DirectRouteBackoff?
        for delay in [30, 60, 120, 240, 300, 300] {
            let failure = DirectRouteBackoff(macID: "home", previous: previous, now: now)
            XCTAssertFalse(failure.blocksUpgrade(to: "other", now: now))
            now = now.advanced(by: .seconds(delay))
            XCTAssertTrue(failure.blocksUpgrade(to: "home", now: now.advanced(by: .milliseconds(-1))))
            XCTAssertFalse(failure.blocksUpgrade(to: "home", now: now))
            previous = failure
        }

        now = now.advanced(by: .seconds(600))
        let reset = DirectRouteBackoff(macID: "home", previous: previous, now: now)
        XCTAssertTrue(reset.blocksUpgrade(to: "home", now: now.advanced(by: .seconds(29))))
        XCTAssertFalse(reset.blocksUpgrade(to: "home", now: now.advanced(by: .seconds(30))))
    }

    func testLateEchoGraceIsBoundedByOriginalChallengeStart() {
        XCTAssertEqual(RouteEchoPolicy.graceSleep(elapsed: .milliseconds(1500), path: .stable, waking: false),
                       .milliseconds(200))
        XCTAssertEqual(RouteEchoPolicy.graceSleep(elapsed: .milliseconds(5950), path: .stable, waking: false),
                       .milliseconds(50))
        XCTAssertNil(RouteEchoPolicy.graceSleep(elapsed: .seconds(6), path: .stable, waking: false))
        XCTAssertEqual(RouteEchoPolicy.graceSleep(elapsed: .seconds(5), path: .stable, waking: false), .milliseconds(200))
        XCTAssertEqual(RouteEchoPolicy.graceSleep(elapsed: .milliseconds(2950), path: .changing, waking: false), .milliseconds(50))
        XCTAssertNil(RouteEchoPolicy.graceSleep(elapsed: .seconds(3), path: .changing, waking: false))
    }

    func testUnavailablePathsAndWakeProbesNeverExtendTheRetryWindow() {
        for elapsed in [Duration.milliseconds(1500), .seconds(2), .milliseconds(2800)] {
            XCTAssertNil(RouteEchoPolicy.graceSleep(elapsed: elapsed, path: .unavailable, waking: false))
            XCTAssertNil(RouteEchoPolicy.graceSleep(elapsed: elapsed, path: .stable, waking: true))
        }
    }

    func testAcceptsIPv4OnlyOnAllowedInterfacePrefix() {
        let records = [
            record("en0", address: [192, 168, 4, 20], mask: [255, 255, 255, 0]),
            record("utun3", address: [10, 8, 0, 2], mask: [255, 255, 255, 0]),
        ]

        XCTAssertEqual(
            OutpostRouteDiscovery.matchingInterfaceName(
                address: Data([192, 168, 4, 99]),
                requiredInterfaceName: nil,
                allowedInterfaceNames: ["en0"],
                records: records
            ),
            "en0"
        )
        XCTAssertNil(OutpostRouteDiscovery.matchingInterfaceName(
            address: Data([10, 8, 0, 9]),
            requiredInterfaceName: nil,
            allowedInterfaceNames: ["en0"],
            records: records
        ))
    }

    func testRejectsOffLinkAndWrongAddressFamily() {
        let records = [record("en0", address: [192, 168, 4, 20], mask: [255, 255, 255, 0])]

        XCTAssertNil(OutpostRouteDiscovery.matchingInterfaceName(
            address: Data([192, 168, 5, 1]),
            requiredInterfaceName: nil,
            allowedInterfaceNames: ["en0"],
            records: records
        ))
        XCTAssertNil(OutpostRouteDiscovery.matchingInterfaceName(
            address: Data(repeating: 0, count: 16),
            requiredInterfaceName: nil,
            allowedInterfaceNames: ["en0"],
            records: records
        ))
    }

    func testIPv6PrefixAndScopeMustMatchAllowedInterface() {
        let prefix = Data([0xfe, 0x80] + Array(repeating: 0, count: 14))
        let mask = Data([0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff] + Array(repeating: 0, count: 8))
        let records = [OutpostRouteDiscovery.InterfaceRecord(name: "en0", address: prefix, netmask: mask)]
        let peer = Data([0xfe, 0x80] + Array(repeating: 0, count: 13) + [0x42])

        XCTAssertEqual(OutpostRouteDiscovery.matchingInterfaceName(
            address: peer,
            requiredInterfaceName: "en0",
            allowedInterfaceNames: ["en0"],
            records: records
        ), "en0")
        XCTAssertNil(OutpostRouteDiscovery.matchingInterfaceName(
            address: peer,
            requiredInterfaceName: "en1",
            allowedInterfaceNames: ["en0"],
            records: records
        ))
    }

    func testWebSocketParametersRequireWiFi() {
        let parameters = OutpostRouteDiscovery.parameters()

        XCTAssertEqual(parameters.requiredInterfaceType, .wifi)
        XCTAssertFalse(parameters.includePeerToPeer)
        XCTAssertTrue(parameters.defaultProtocolStack.applicationProtocols.first is NWProtocolWebSocket.Options)
    }

    func testBonjourResolutionUsesWiFiUDPWithoutApplicationProtocol() {
        let parameters = OutpostRouteDiscovery.resolutionParameters()

        XCTAssertEqual(parameters.requiredInterfaceType, .wifi)
        XCTAssertFalse(parameters.includePeerToPeer)
        XCTAssertTrue(parameters.defaultProtocolStack.transportProtocol is NWProtocolUDP.Options)
        XCTAssertTrue(parameters.defaultProtocolStack.applicationProtocols.isEmpty)
    }

    private func record(_ name: String, address: [UInt8], mask: [UInt8]) -> OutpostRouteDiscovery.InterfaceRecord {
        OutpostRouteDiscovery.InterfaceRecord(name: name, address: Data(address), netmask: Data(mask))
    }
}
