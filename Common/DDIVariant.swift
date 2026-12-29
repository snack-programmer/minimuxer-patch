//
//  DDIVariant.swift
//  MinimuxerCommon
//
//  Chooses the Developer Disk Image layout that matches the connected device.
//

import Foundation

/// The two Developer Disk Image layouts used by modern iOS releases.
///
/// iOS up to 26.3 mounts a personalized image through `mobile_image_mounter`.
/// iOS 26.4 and later ship the DDI as a Cryptex1 image and install it through
/// `cryptexd` instead.
public enum DDIVariant: String, CaseIterable, Sendable {
    case iOSPersonalized = "Xcode_iOS_DDI_Personalized"
    case iOSCryptex = "Xcode_iOS_DDI_Cryptex"

    public init?(productType: String, majorVersion: Int, minorVersion: Int) {
        guard ["iPhone", "iPad", "iPod"].contains(where: { productType.hasPrefix($0) }) else {
            return nil
        }
        let usesCryptex = majorVersion > 26 || (majorVersion == 26 && minorVersion >= 4)
        self = usesCryptex ? .iOSCryptex : .iOSPersonalized
    }

    public var usesCryptex: Bool { self == .iOSCryptex }

    /// File names expected by `cryptex1_assets_load` and the personalized image
    /// mounter. They are cached together under Documents/DDI/<variant>/.
    public var fileNames: [String] {
        let common = [
            "BuildManifest.plist",
            "Image.dmg",
            "Image.dmg.trustcache"
        ]
        return usesCryptex
            ? common + ["Image.dmg.cryptex_info", "Image.dmg.root_hash"]
            : common
    }

    public var downloadBaseURL: URL {
        URL(string: "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/refs/heads/main/PersonalizedImages/\(rawValue)/")!
    }
}
