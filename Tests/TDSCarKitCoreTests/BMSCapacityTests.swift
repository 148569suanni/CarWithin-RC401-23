import XCTest
@testable import TDSCarKitCore

final class BMSCapacityTests: XCTestCase {
    func testReportedZeroRemainsAvailableAndMissingDataRemainsUnknown() {
        var values = BMSValues(); values.capacity = 170; values.remaining = 0
        let reading = values.reading(.dl)
        var capabilities = BMSFieldCapabilities(family: .dl)
        capabilities.observe(reading)
        XCTAssertEqual(capabilities.availability(of: .capacitySummary, reading: reading), .available)
        XCTAssertEqual(ANTBMSCardConfiguration.Field.capacitySummary.text(reading), "0.00/170.0Ah")
        let missing = BMSValues().reading(.dl)
        XCTAssertEqual(capabilities.availability(of: .capacitySummary, reading: missing), .temporarilyMissing)
        XCTAssertEqual(ANTBMSCardConfiguration.Field.capacitySummary.text(missing), "--/--Ah")
        XCTAssertEqual(capabilities.availability(of: .capacitySummary, reading: nil), .temporarilyMissing)
    }

    func testEitherCapacityComponentMakesSummaryAvailable() {
        for key in ["capacity", "remaining"] {
            var values = BMSValues()
            if key == "capacity" { values.capacity = 170 } else { values.remaining = 0 }
            let reading = values.reading(.dl)
            var caps = BMSFieldCapabilities(family: .dl); caps.observe(reading)
            XCTAssertEqual(caps.availability(of: .capacitySummary, reading: reading), .available)
            XCTAssertEqual(ANTBMSCardConfiguration.Field.capacitySummary.text(reading), key == "capacity" ? "--/170.0Ah" : "0.00/--Ah")
        }
    }

    func testCapacitySourceAndCalculatedRemainingExplanationStayExplicit() {
        var values = BMSValues(); values.capacity = 170; values.remaining = 85
        values.details["剩余容量来源"] = "SOC × 额定容量（计算值）"
        let reading = values.reading(.luxing)
        let capabilities = BMSFieldCapabilities(family: .luxing)
        XCTAssertEqual(capabilities.explanation(of: .capacitySummary, reading: reading), "SOC × 额定容量（计算值）；总容量为设备额定或配置容量，不代表实测健康容量")
        let reported = values.reading(.ant)
        var direct = reported; direct.extraDetails.removeValue(forKey: "剩余容量来源")
        XCTAssertEqual(BMSFieldCapabilities(family: .ant).explanation(of: .capacitySummary, reading: direct), "设备报告的剩余容量；总容量为设备额定或配置容量，不代表实测健康容量")
    }

    func testLegacyProtocolsDoNotAdvertiseUnsupportedCapacity() {
        for (family, variant) in [(BMSFamily.jikong, "JK04"), (.yanyang, "旧 A")] {
            var values = BMSValues(); values.voltage = 80; values.details["协议"] = variant
            let reading = values.reading(family)
            var capabilities = BMSFieldCapabilities(family: family); capabilities.observe(reading)
            XCTAssertEqual(capabilities.availability(of: .capacitySummary, reading: reading), .notProvided)
        }
    }
}
