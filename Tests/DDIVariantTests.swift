import XCTest
@testable import MinimuxerCommon

final class DDIVariantTests: XCTestCase {
    func testVariantThreshold() {
        XCTAssertEqual(DDIVariant(productType: "iPhone17,1", majorVersion: 26, minorVersion: 3), .iOSPersonalized)
        XCTAssertEqual(DDIVariant(productType: "iPhone17,1", majorVersion: 26, minorVersion: 4), .iOSCryptex)
        XCTAssertEqual(DDIVariant(productType: "iPhone17,1", majorVersion: 27, minorVersion: 0), .iOSCryptex)
        XCTAssertEqual(DDIVariant(productType: "iPad13,1", majorVersion: 26, minorVersion: 4), .iOSCryptex)
        XCTAssertNil(DDIVariant(productType: "Mac14,2", majorVersion: 27, minorVersion: 0))
    }

    func testFileNamesAndCryptexFlag() {
        XCTAssertTrue(DDIVariant.iOSCryptex.usesCryptex)
        XCTAssertFalse(DDIVariant.iOSPersonalized.usesCryptex)
        XCTAssertTrue(DDIVariant.iOSCryptex.fileNames.contains("Image.dmg.cryptex_info"))
        XCTAssertTrue(DDIVariant.iOSCryptex.fileNames.contains("Image.dmg.root_hash"))
        XCTAssertFalse(DDIVariant.iOSPersonalized.fileNames.contains("Image.dmg.cryptex_info"))
    }
}
