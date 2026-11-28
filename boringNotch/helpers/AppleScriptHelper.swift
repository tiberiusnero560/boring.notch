//
//  AppleScriptHelper.swift
//  boringNotch
//
//  Created by Alexander on 2025-03-29.
//

import Foundation

class AppleScriptHelper {
    /// NSAppleScript isn't safe to use concurrently, so all scripts run on one serial queue.
    private static let queue = DispatchQueue(label: "BoringNotch.AppleScriptHelper", qos: .userInitiated)

    /// Compiled scripts keyed by source. Compiling is the expensive part of running a script,
    /// and the same playback-info scripts run on every player notification. Bounded because
    /// some scripts embed dynamic values (volume, seek position).
    private static let compiledScripts: NSCache<NSString, NSAppleScript> = {
        let cache = NSCache<NSString, NSAppleScript>()
        cache.countLimit = 32
        return cache
    }()

    @discardableResult
    class func execute(_ scriptText: String) async throws -> NSAppleEventDescriptor? {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let interval = PerfLog.begin("AppleScript")
                var error: NSDictionary?
                let wasCached = compiledScripts.object(forKey: scriptText as NSString) != nil
                defer {
                    PerfLog.count("AppleScript.run")
                    interval.end("\(wasCached ? "cached" : "compiled") \(scriptSummary(scriptText))\(error != nil ? " ERROR" : "")")
                }
                guard let script = compiledScript(for: scriptText, error: &error) else {
                    continuation.resume(throwing: makeError(error))
                    return
                }
                let descriptor: NSAppleEventDescriptor? = script.executeAndReturnError(&error)
                if let descriptor {
                    continuation.resume(returning: descriptor)
                } else {
                    continuation.resume(throwing: makeError(error))
                }
            }
        }
    }
    
    class func executeVoid(_ scriptText: String) async throws {
        _ = try await execute(scriptText)
    }

    /// Must be called on `queue`.
    private static func compiledScript(for source: String, error: inout NSDictionary?) -> NSAppleScript? {
        let key = source as NSString
        if let cached = compiledScripts.object(forKey: key) {
            return cached
        }
        guard let script = NSAppleScript(source: source), script.compileAndReturnError(&error) else {
            return nil
        }
        compiledScripts.setObject(script, forKey: key)
        return script
    }

    /// First meaningful line of a script, for logs.
    private static func scriptSummary(_ source: String) -> String {
        let lines = source.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let line = lines.first { !$0.isEmpty && !$0.hasPrefix("tell application") } ?? lines.first ?? ""
        let app = source.contains("\"Spotify\"") ? "Spotify" : source.contains("\"Music\"") ? "Music" : "?"
        return "[\(app)] \(line.prefix(50))"
    }

    private static func makeError(_ error: NSDictionary?) -> NSError {
        if let error {
            return NSError(domain: "AppleScriptError", code: 1, userInfo: error as? [String: Any])
        }
        return NSError(domain: "AppleScriptError", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown error"])
    }
}
