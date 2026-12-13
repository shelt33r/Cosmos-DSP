//
//  AppPaths.swift
//  Cosmos Music Player
//
//  Crash-safe storage locations. Sideloaded builds (GBox, AltStore, etc.)
//  are re-signed without App Group / iCloud entitlements, so
//  containerURL(forSecurityApplicationGroupIdentifier:) returns nil and
//  CloudKit calls may trap. Everything here falls back to the app sandbox.
//

import Foundation

enum AppPaths {
    static let appGroupIdentifier = "group.dev.clq.Cosmos-Music-Player"

    /// App Group container when available (real entitlements), nil otherwise.
    static var appGroupContainerURL: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)
    }

    /// App Group container, or the app's own Application Support folder.
    static var sharedContainerURL: URL {
        appGroupContainerURL ?? applicationSupportURL
    }

    static var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Documents", isDirectory: true)
    }

    static var applicationSupportURL: URL {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Ensures `Documents/` exists and is non-empty (creates an empty `.keep`
    /// file if needed) so iOS immediately shows the app's folder under
    /// "On My iPhone" in the Files app.
    static func ensureDocumentsFolderVisible() {
        let fm = FileManager.default
        let docs = documentsURL
        try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let contents = (try? fm.contentsOfDirectory(atPath: docs.path)) ?? []
        if contents.isEmpty {
            let keepURL = docs.appendingPathComponent(".keep")
            fm.createFile(atPath: keepURL.path, contents: Data())
        }
    }
}
