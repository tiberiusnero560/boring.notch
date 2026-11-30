//
//  LyricsCache.swift
//  boringNotch
//
//  Small on-disk LRU cache of fetched lyrics.
//

import CryptoKit
import Defaults
import Foundation

/// One JSON file per song in Caches/Lyrics. Read on track change before hitting LRCLIB, so
/// repeat plays need no network. Only songs that have lyrics are stored; entries are refreshed
/// after 90 days; least-recently-used files are evicted beyond the size limit (Settings).
enum LyricsCache {
    struct Entry: Codable {
        let plain: String
        let synced: String
        let fetchedAt: Date
    }

    private static let maxAge: TimeInterval = 90 * 24 * 60 * 60
    private static let queue = DispatchQueue(label: "BoringNotch.LyricsCache", qos: .utility)

    private static var directory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let url = caches.appendingPathComponent("Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Limit in bytes; 0 disables the cache entirely.
    private static var limitBytes: Int { Defaults[.lyricsCacheLimitMB] * 1_048_576 }

    private static func fileURL(title: String, artist: String) -> URL? {
        let key = "\(artist.lowercased())|\(title.lowercased())"
        let name = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory?.appendingPathComponent(name).appendingPathExtension("json")
    }

    static func load(title: String, artist: String) async -> Entry? {
        guard limitBytes > 0 else { return nil }
        return await withCheckedContinuation { continuation in
            queue.async {
                guard let url = fileURL(title: title, artist: artist),
                      let data = try? Data(contentsOf: url),
                      let entry = try? JSONDecoder().decode(Entry.self, from: data),
                      Date().timeIntervalSince(entry.fetchedAt) < maxAge
                else {
                    continuation.resume(returning: nil)
                    return
                }
                // Mark as recently used for LRU eviction
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
                continuation.resume(returning: entry)
            }
        }
    }

    static func store(title: String, artist: String, plain: String, synced: String) {
        guard limitBytes > 0, !(plain.isEmpty && synced.isEmpty) else { return }
        queue.async {
            guard let url = fileURL(title: title, artist: artist),
                  let data = try? JSONEncoder().encode(Entry(plain: plain, synced: synced, fetchedAt: Date()))
            else { return }
            try? data.write(to: url, options: .atomic)
            evictIfNeeded()
        }
    }

    /// Size and file count, for Settings.
    static func usage() async -> (files: Int, bytes: Int) {
        await withCheckedContinuation { continuation in
            queue.async {
                let files = cachedFiles()
                continuation.resume(returning: (files.count, files.reduce(0) { $0 + $1.size }))
            }
        }
    }

    static func clear() {
        queue.async {
            for file in cachedFiles() { try? FileManager.default.removeItem(at: file.url) }
        }
    }

    /// Re-applies the size limit (e.g. after the user lowers it in Settings).
    static func enforceLimit() {
        queue.async {
            if limitBytes == 0 {
                for file in cachedFiles() { try? FileManager.default.removeItem(at: file.url) }
            } else {
                evictIfNeeded()
            }
        }
    }

    // MARK: - Private (run on `queue`)

    private static func cachedFiles() -> [(url: URL, size: Int, used: Date)] {
        guard let directory,
              let urls = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])
        else { return [] }
        return urls.compactMap { url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return (url, values?.fileSize ?? 0, values?.contentModificationDate ?? .distantPast)
        }
    }

    private static func evictIfNeeded() {
        var files = cachedFiles()
        var total = files.reduce(0) { $0 + $1.size }
        guard total > limitBytes else { return }
        files.sort { $0.used < $1.used } // least recently used first
        for file in files where total > limitBytes {
            try? FileManager.default.removeItem(at: file.url)
            total -= file.size
        }
    }
}
