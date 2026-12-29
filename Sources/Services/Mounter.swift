//
//  Mounter.swift
//  Minimuxer
//
//  Original Rust Implementation by @jkcoxson
//  Swift Port created by Magesh K on 02/03/26.
//

import Foundation
import ZIPFoundation
internal import DeviceGatewayAPI
internal import MinimuxerCommon

final internal class Mounter {
    let deviceProvider: DeviceProvider
    var gateway: any DeviceGatewayAPI {
        deviceProvider.gateway
    }
    let proxyServer: UsbmuxdProxyServer
    let endpoint: DeviceEndpoint

    init(deviceProvider: DeviceProvider, proxyServer: UsbmuxdProxyServer, endpoint: DeviceEndpoint) {
        self.deviceProvider = deviceProvider
        self.proxyServer = proxyServer
        self.endpoint = endpoint
    }

    @discardableResult
    @concurrent func mount(docsPath: String) async throws -> Bool {
        // Direct Lockdown reaches the device through its usbmuxd relay, so the
        // normal remote-endpoint IP is intentionally empty in that mode.
        if gateway.requiresReachableEndpoint {
            guard (try? await self.endpoint.ip()) != nil else {
                debugLog("[minimuxer] mounter: device IP not available")
                throw MinimuxerError.noDevice("Reachable device IP not found")
            }
        }

        let path = docsPath.hasPrefix("file://") ? String(docsPath.dropFirst(7)) : docsPath
        let documentsPath = path.hasSuffix("/") ? String(path.dropLast()) : path
        let dmgDocsPath = documentsPath + "/DMG"

        let versionString = try await gateway.getLockdownValue(key: "ProductVersion")
        let version = try parseVersion(versionString)

        if version.major < 17 {
            try? FileManager.default.createDirectory(atPath: dmgDocsPath, withIntermediateDirectories: true)
            if try await gateway.isDDIMounted() {
                verboseLog("[minimuxer] mounter: DeveloperDiskImage is already mounted. Bypassing mount.")
                return false
            }
            try await performPre17Mount(iosVersion: versionString, dmgDocsPath: dmgDocsPath)
            return true
        }

        let productType = try await gateway.getLockdownValue(key: "ProductType")
        guard let variant = DDIVariant(
            productType: productType,
            majorVersion: version.major,
            minorVersion: version.minor
        ) else {
            throw MinimuxerError.mount(
                protocol: gateway.pairingFileType,
                reason: "Unsupported DDI device type '\(productType)'"
            )
        }
        debugLog("[minimuxer] mounter: target \(variant.rawValue) (\(variant.usesCryptex ? "cryptex" : "personalized")) on iOS \(versionString)")

        if try await gateway.isDDIMounted(variant: variant) {
            verboseLog("[minimuxer] mounter: the matching DeveloperDiskImage is already mounted. Bypassing mount.")
            return false
        }

        let directory = try await DDIFileStore(docsPath: docsPath).withFiles(for: variant)
        do {
            if variant.usesCryptex {
                debugLog("[minimuxer] mounter: installing Cryptex DDI from \(directory.path)")
                try await gateway.mountCryptexDdi(directoryPath: directory.path)
            } else {
                let (imageData, trustcacheData, manifestData) = try loadPersonalizedImage(from: directory)
                debugLog(
                    "[minimuxer] Mounting DDI " +
                    "(image=\(imageData.count) bytes, " +
                    "trustcache=\(trustcacheData.count) bytes, " +
                    "manifest=\(manifestData.count) bytes)"
                )
                try await gateway.mountPersonalizedDdi(
                    image: imageData,
                    trustcache: trustcacheData,
                    manifest: manifestData
                )
            }
        } catch {
            // A mount can report an error after the image was actually
            // installed; verify the device state before failing.
            if (try? await gateway.isDDIMounted(variant: variant)) == true {
                verboseLog("[minimuxer] mounter: mount reported an error but the DDI is now mounted")
            } else {
                throw error
            }
        }

        verboseLog("[minimuxer] mounter: DDI mounted successfully")
        return true
    }

    private func parseVersion(_ versionString: String) throws -> (major: Int, minor: Int) {
        let components = versionString.split(separator: ".", omittingEmptySubsequences: false)
        guard let major = components.first.flatMap({ Int($0) }) else {
            debugLog("[minimuxer] mounter: failed to parse major iOS version from ProductVersion '\(versionString)'")
            throw MinimuxerError.invalidProductVersion(versionString)
        }
        let minor = components.count > 1 ? (Int(components[1]) ?? 0) : 0
        return (major, minor)
    }

    private func performPre17Mount(iosVersion: String, dmgDocsPath: String) async throws {
        let (dmgData, sigData) = try loadPre17Image(iosVersion: iosVersion, dmgDocsPath: dmgDocsPath)
        verboseLog("[minimuxer] Uploading and mounting image (dmg=\(dmgData.count) bytes, sig=\(sigData.count) bytes)...")
        try await self.gateway.mountDeveloperImage(image: dmgData, signature: sigData)
        verboseLog("[minimuxer] Successfully mounted the image")
    }

    private func loadPre17Image(iosVersion: String, dmgDocsPath: String) throws -> (Data, Data) {
        let dmgURL = URL(fileURLWithPath: "\(dmgDocsPath)/\(iosVersion).dmg")
        let sigURL = URL(fileURLWithPath: "\(dmgDocsPath)/\(iosVersion).dmg.signature")
        verboseLog("[minimuxer] Pre17 DMG: \(dmgURL.path)")
        verboseLog("[minimuxer] Pre17 Signature: \(sigURL.path)")

        if !FileManager.default.fileExists(atPath: dmgURL.path) || !FileManager.default.fileExists(atPath: sigURL.path) {
            verboseLog("[minimuxer] Downloading iOS \(iosVersion) DMG...")
            guard let url = URL(string: MinimuxerConstants.pre17VersionsURL),
                  let data = try? Data(contentsOf: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
                  let dmgUrlStr = json[iosVersion],
                  let dmgUrl = URL(string: dmgUrlStr) else 
            {
                debugLog("[minimuxer] ERROR: Unable to download DMG dictionary or find version")
                throw MinimuxerError.downloadImage("Failed to retrieve pre-17 versions plist or find iOS \(iosVersion) DMG URL")
            }

            let zipURL = URL(fileURLWithPath: "\(dmgDocsPath)/dmg.zip")
            let tmpURL = URL(fileURLWithPath: "\(dmgDocsPath)/tmp")
            defer {
                try? FileManager.default.removeItem(at: zipURL)
                try? FileManager.default.removeItem(at: tmpURL)
            }

            try Data(contentsOf: dmgUrl).write(to: zipURL)
            try? FileManager.default.removeItem(at: tmpURL)
            try FileManager.default.createDirectory(at: tmpURL, withIntermediateDirectories: true)
            try FileManager.default.unzipItem(at: zipURL, to: tmpURL)

            for item in try FileManager.default.contentsOfDirectory(atPath: tmpURL.path) {
                let itemURL = tmpURL.appendingPathComponent(item)
                let isDirectory = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
                guard isDirectory, !item.contains("__MACOSX") else { continue }
                let dmgFile = itemURL.appendingPathComponent("DeveloperDiskImage.dmg")
                let sigFile = itemURL.appendingPathComponent("DeveloperDiskImage.dmg.signature")
                if FileManager.default.fileExists(atPath: dmgFile.path) 
                {
                    try? FileManager.default.removeItem(at: dmgURL)
                    try? FileManager.default.removeItem(at: sigURL)
                    try FileManager.default.moveItem(at: dmgFile, to: dmgURL)
                    try FileManager.default.moveItem(at: sigFile, to: sigURL)
                }
            }
        }

        verboseLog("[minimuxer] Reading pre-17 image files into memory")
        guard let dmgData = try? Data(contentsOf: dmgURL),
              let sigData = try? Data(contentsOf: sigURL) else 
        {
            debugLog("[minimuxer] ERROR: Unable to read developer disk image or signature files")
            throw MinimuxerError.mount(protocol: .lockdown, reason: "Unable to read pre-17 image files at: \(dmgURL.path)")
        }
        return (dmgData, sigData)
    }

    private func loadPersonalizedImage(from directory: URL) throws -> (Data, Data, Data) {
        let imageURL = directory.appendingPathComponent("Image.dmg")
        let trustcacheURL = directory.appendingPathComponent("Image.dmg.trustcache")
        let manifestURL = directory.appendingPathComponent("BuildManifest.plist")

        for url in [imageURL, trustcacheURL, manifestURL] {
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw MinimuxerError.mount(
                    protocol: gateway.pairingFileType,
                    reason: "Cached DDI is missing \(url.lastPathComponent)"
                )
            }
        }

        return (
            try Data(contentsOf: imageURL),
            try Data(contentsOf: trustcacheURL),
            try Data(contentsOf: manifestURL)
        )
    }
}
