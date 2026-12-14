//
//  TrackTagWriter.swift
//  Cosmos Music Player
//
//  Writes basic audio metadata tags (title, artist, album, track number)
//  directly into the audio file on disk using SFBAudioEngine (CXXTagLib),
//  without re-encoding audio.
//

import Foundation
import SFBAudioEngine

enum TrackTagWriter {
    enum WriteError: LocalizedError {
        case fileNotFound
        case invalidTrackNumber

        var errorDescription: String? {
            switch self {
            case .fileNotFound:
                return "Файл не найден на диске."
            case .invalidTrackNumber:
                return "Некорректный номер трека."
            }
        }
    }

    static func writeTags(
        toPath path: String,
        title: String,
        artist: String,
        album: String,
        trackNumber: Int?
    ) throws {
        let fileURL = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw WriteError.fileNotFound
        }

        let audioFile = try AudioFile(readingPropertiesAndMetadataFrom: fileURL)

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedAlbum = album.trimmingCharacters(in: .whitespacesAndNewlines)

        audioFile.metadata.title = trimmedTitle.isEmpty ? nil : trimmedTitle
        audioFile.metadata.artist = trimmedArtist.isEmpty ? nil : trimmedArtist
        audioFile.metadata.albumTitle = trimmedAlbum.isEmpty ? nil : trimmedAlbum
        audioFile.metadata.trackNumber = trackNumber

        try audioFile.writeMetadata()

        // Ensure modification date advances so LibraryIndexer fingerprint
        // comparison always picks up the updated file immediately.
        let now = Date()
        if let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
           let mtime = attrs[.modificationDate] as? Date,
           mtime.timeIntervalSince1970 >= now.timeIntervalSince1970 - 0.5 {
            try? FileManager.default.setAttributes(
                [.modificationDate: mtime.addingTimeInterval(1.0)],
                ofItemAtPath: fileURL.path
            )
        }
    }
}
