import XCTest
@testable import YukiEngineKit

// buildServiceConfig cases ported from
// the legacy Node engine's src/__tests__/discovery.test.ts. The live-mDNS round-trip
// is integration (verified in Mac 对拍), not a unit test.
final class DiscoveryTests: XCTestCase {
    func testAdvertisesAsYukiTcpWithVersionInTxt() {
        let cfg = buildServiceConfig(AdvertiseOpts(port: 37420, version: "0.1.0"))
        XCTAssertEqual(cfg.type, yukiServiceType)
        XCTAssertEqual(cfg.proto, "tcp")
        XCTAssertEqual(cfg.fullType, "_yuki._tcp.")
        XCTAssertEqual(cfg.port, 37420)
        XCTAssertEqual(cfg.name, "Yuki Helper")
        XCTAssertEqual(cfg.txt["version"], "0.1.0")
    }

    func testIncludesHostInTxtOnlyWhenProvided() {
        XCTAssertNil(buildServiceConfig(AdvertiseOpts(port: 1, version: "1")).txt["host"])
        XCTAssertEqual(
            buildServiceConfig(AdvertiseOpts(port: 1, version: "1", host: "mac.local")).txt["host"],
            "mac.local")
    }

    func testHonoursCustomServiceName() {
        XCTAssertEqual(
            buildServiceConfig(AdvertiseOpts(port: 1, version: "1", name: "Someone's Mac")).name,
            "Someone's Mac")
    }
}
