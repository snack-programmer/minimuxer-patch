//
//  DDIFileStore.swift
//  Minimuxer
//
//  Persistent cache for Developer Disk Image files. Each DDI variant lives
//  under Documents/DDI/<variant>/ so the right files are reused after the
//  first download and after app relaunches.
//

import Foundation
internal import DeviceGatewayAPI
internal import MinimuxerCommon

actor DDIFileStore {
    private let fileManager = FileManager.default
    private let rootURL: URL
    private let legacyRootURL: URL
    private var downloads: [DDIVariant: Task<URL, Error>] = [:]

    init(docsPath: String) {
        let path = docsPath.hasPrefix("file://") ? String(docsPath.dropFirst(7)) : docsPath
        let documents = URL(fileURLWithPath: path, isDirectory: true)
        rootURL = documents.appendingPathComponent("DDI", isDirectory: true)
        legacyRootURL = documents.appendingPathComponent("DMG", isDirectory: true)
    }

    /// Returns a directory containing every file for `variant`, downloading
    /// only the missing files.
    func withFiles(for variant: DDIVariant) async throws -> URL {
        if let ongoing = downloads[variant] {
            return try await ongoing.value
        }

        let task = Task {
            try await self.downloadMissingFiles(for: variant)
        }
        downloads[variant] = task
        defer { downloads[variant] = nil }
        return try await task.value
    }

    private func downloadMissingFiles(for variant: DDIVariant) async throws -> URL {
        let directory = rootURL.appendingPathComponent(variant.rawValue, isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let files = variant.fileNames
        for (index, filename) in files.enumerated() {
            let destination = directory.appendingPathComponent(filename)
            if fileManager.fileExists(atPath: destination.path) {
                continue
            }

            // Reuse the old DMG cache for personalized images so existing
            // installs do not need to download them again.
            if !variant.usesCryptex {
                let legacy = legacyRootURL.appendingPathComponent(filename)
                if fileManager.fileExists(atPath: legacy.path),
                   (try? fileManager.copyItem(at: legacy, to: destination)) != nil {
                    verboseLog("[minimuxer] DDI: reused legacy \(filename) for \(variant.rawValue)")
                    continue
                }
            }

            let url = variant.downloadBaseURL.appendingPathComponent(filename)
            verboseLog("[minimuxer] DDI: downloading \(filename) (\(index + 1)/\(files.count)) for \(variant.rawValue)…")
            try await downloadFile(from: url, to: destination)
        }

        verboseLog("[minimuxer] DDI: files for \(variant.rawValue) are cached in Documents/DDI.")
        return directory
    }

    private func downloadFile(from url: URL, to destination: URL) async throws {
        var request = URLRequest(url: url)
        request.timeoutInterval = 180

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let task = URLSession.shared.downloadTask(with: request) { temporaryURL, response, error in
                if let error {
                    continuation.resume(throwing: MinimuxerError.downloadImage(
                        "Failed to download \(url.lastPathComponent) from \(url.absoluteString): \(error.localizedDescription)"
                    ))
                    return
                }
                guard let httpResponse = response as? HTTPURLResponse else {
                    continuation.resume(throwing: MinimuxerError.downloadImage(
                        "Invalid response while downloading \(url.lastPathComponent)"
                    ))
                    return
                }
                guard (200..<300).contains(httpResponse.statusCode) else {
                    continuation.resume(throwing: MinimuxerError.downloadImage(
                        "DDI server returned HTTP \(httpResponse.statusCode) for \(url.lastPathComponent)"
                    ))
                    return
                }
                guard let temporaryURL else {
                    continuation.resume(throwing: MinimuxerError.downloadImage(
                        "Download of \(url.lastPathComponent) produced no file"
                    ))
                    return
                }

                do {
                    let fileManager = FileManager.default
                    if fileManager.fileExists(atPath: destination.path) {
                        try fileManager.removeItem(at: destination)
                    }
                    try fileManager.moveItem(at: temporaryURL, to: destination)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: MinimuxerError.downloadImage(
                        "Failed to store \(url.lastPathComponent): \(error.localizedDescription)"
                    ))
                }
            }
            task.resume()
        }
    }
}
