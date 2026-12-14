//
//  LyricsFileManager.swift
//  Cosmos Music Player
//
//  Offline LRC sidecar file manager: reads, writes, deletes, and shifts
//  [mm:ss.xx] timestamps for `.lrc` files stored alongside audio tracks.
//

import Foundation

enum LyricsFileManager {
    private static let timestampRegex = try? NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:\.(\d{1,3}))?\]"#,
        options: []
    )

    static func lrcURL(for track: Track) -> URL {
        URL(fileURLWithPath: track.path)
            .deletingPathExtension()
            .appendingPathExtension("lrc")
    }

    static func loadEditableLyrics(for track: Track) async -> String {
        let url = lrcURL(for: track)
        if FileManager.default.fileExists(atPath: url.path),
           let data = try? Data(contentsOf: url),
           let text = String(data: data, encoding: .utf8) {
            return text
        }
        return await LyricsManager.shared.loadEmbeddedLyricsText(for: track) ?? ""
    }

    static func saveLRC(_ content: String, for track: Track) throws {
        let url = lrcURL(for: track)
        let fm = FileManager.default
        if content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if fm.fileExists(atPath: url.path) {
                try fm.removeItem(at: url)
            }
        } else {
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        NotificationCenter.default.post(
            name: NSNotification.Name("LyricsUpdated"),
            object: track.stableId
        )
    }

    static func formatTimestamp(_ time: TimeInterval) -> String {
        let clamped = max(0, time)
        let totalCentiseconds = Int((clamped * 100.0).rounded())
        let minutes = totalCentiseconds / 6000
        let seconds = (totalCentiseconds % 6000) / 100
        let centiseconds = totalCentiseconds % 100
        return String(format: "[%02d:%02d.%02d]", minutes, seconds, centiseconds)
    }

    static func shiftTimestamps(in text: String, by delta: TimeInterval) -> String {
        guard let regex = timestampRegex else { return text }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard match.numberOfRanges >= 3 else { continue }
            let minutesStr = nsText.substring(with: match.range(at: 1))
            let secondsStr = nsText.substring(with: match.range(at: 2))
            let minutes = Double(minutesStr) ?? 0
            let seconds = Double(secondsStr) ?? 0

            var fraction = 0.0
            let fracRange = match.range(at: 3)
            if fracRange.location != NSNotFound {
                let fracStr = nsText.substring(with: fracRange)
                let denom = pow(10.0, Double(fracStr.count))
                fraction = (Double(fracStr) ?? 0) / denom
            }

            let currentTime = minutes * 60.0 + seconds + fraction
            let shifted = max(0.0, currentTime + delta)
            mutable.replaceCharacters(in: match.range, with: formatTimestamp(shifted))
        }
        return mutable as String
    }
}
