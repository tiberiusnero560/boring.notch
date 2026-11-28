//
//  AppIcons.swift
//  boringNotch
//
//  Created by Harsh Vardhan  Goswami  on 16/08/24.
//

import SwiftUI
import AppKit

struct AppIcons {
    
    func getIcon(file path: String) -> NSImage? {
        guard FileManager.default.fileExists(atPath: path)
        else { return nil }
        
        return NSWorkspace.shared.icon(forFile: path)
    }
    
    func getIcon(bundleID: String) -> NSImage? {
        guard let path = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: bundleID
        )?.absoluteString
        else { return nil }
        
        return getIcon(file: path)
    }
    
        /// Easily read Info.plist as a Dictionary from any bundle by accessing .infoDictionary on Bundle
    func bundle(forBundleID: String) -> Bundle? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: forBundleID)
        else { return nil }
        
        return Bundle(url: url)
    }
    
}

/// App icons from NSWorkspace are multi-resolution images with representations up to
/// 1024pt @2x (2048×2048, ~16 MB decoded). Handing those to SwiftUI on every render, as
/// `AppIcon(for:)` used to do, caused transient memory spikes of 100+ MB on track changes.
/// This cache rasterizes each icon once, at the pixel size it's actually displayed at.
/// NSCache and NSWorkspace icon lookups are thread-safe, so this is usable from any context.
enum AppIconCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 24
        return cache
    }()

    static func icon(for bundleID: String, pointSize: CGFloat) -> NSImage? {
        let key = "\(bundleID)@\(Int(pointSize))" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return nil
        }
        let rendered = rasterize(NSWorkspace.shared.icon(forFile: appURL.path), pointSize: pointSize)
        if let rendered {
            cache.setObject(rendered, forKey: key)
            PerfLog.event("AppIcon: rasterized \(bundleID) at \(Int(pointSize))pt")
        }
        return rendered
    }

    static func genericAppIcon(pointSize: CGFloat) -> NSImage {
        let key = "generic@\(Int(pointSize))" as NSString
        if let cached = cache.object(forKey: key) {
            return cached
        }
        let source = NSWorkspace.shared.icon(for: .applicationBundle)
        let rendered = rasterize(source, pointSize: pointSize) ?? source
        cache.setObject(rendered, forKey: key)
        return rendered
    }

    /// Draws the icon into a single bitmap at 2x the point size (Retina) and drops the source.
    private static func rasterize(_ source: NSImage, pointSize: CGFloat) -> NSImage? {
        let pixels = Int(pointSize * 2)
        guard let context = CGContext(
            data: nil,
            width: pixels,
            height: pixels,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        var rect = CGRect(x: 0, y: 0, width: pixels, height: pixels)
        guard let cgSource = source.cgImage(forProposedRect: &rect, context: nil, hints: nil) else { return nil }
        context.interpolationQuality = .high
        context.draw(cgSource, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
        guard let output = context.makeImage() else { return nil }
        return NSImage(cgImage: output, size: NSSize(width: pointSize, height: pointSize))
    }
}

/// Small, cached app icon for SwiftUI. `pointSize` should match the displayed size.
func AppIcon(for bundleID: String, pointSize: CGFloat = 32) -> Image {
    if let icon = AppIconCache.icon(for: bundleID, pointSize: pointSize) {
        return Image(nsImage: icon)
    }
    return Image(nsImage: AppIconCache.genericAppIcon(pointSize: pointSize))
}

/// App icon used as album-art fallback (displayed at up to ~90pt).
func AppIconAsNSImage(for bundleID: String) -> NSImage? {
    AppIconCache.icon(for: bundleID, pointSize: 128)
}
