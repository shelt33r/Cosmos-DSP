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
}
