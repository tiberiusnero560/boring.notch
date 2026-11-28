//
//  Image2Color.swift
//  boringNotch
//
//  Created by Richard Kunkli on 07/08/2024.
//

import SwiftUI
import AppKit
import Cocoa
import Foundation
import CoreGraphics
import Accelerate
import ImageIO

/// Geometry shared by glow generation and display.
enum AlbumArtGlow {
    static let paddingFraction: CGFloat = 0.75
    static var displayScale: CGFloat { 1 + 2 * paddingFraction }
}

extension NSImage {

    
    /// Decodes image data directly at a reduced size using ImageIO, so the full-resolution
    /// bitmap is never allocated. Album art is displayed at most at ~90pt, so 256px is plenty.
    static func downsampled(from data: Data, maxPixelSize: Int = 256) -> NSImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions) else { return nil }
        let thumbnailOptions = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ] as CFDictionary
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    /// Returns a small, pre-blurred copy of the image for glow backgrounds.
    /// The output is padded by `paddingFraction` of the image size on every side so the glow can
    /// bleed outside the artwork bounds; display it at `1 + 2 * paddingFraction` times the art size.
    ///
    /// Uses vImage box blurs (3 passes ≈ Gaussian) on a tiny CPU buffer. This previously used
    /// Core Image, whose first render spun up Metal resources costing ~70 MB of transient memory
    /// on every track change — far more than the 80×80 pixel image being blurred.
    func blurredGlow(pixelSize: Int = 32, paddingFraction: CGFloat = AlbumArtGlow.paddingFraction, sigma: Double = 7) -> NSImage? {
        guard let cgImage = self.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let padding = Int((CGFloat(pixelSize) * paddingFraction).rounded())
        let side = pixelSize + 2 * padding
        let bytesPerRow = side * 4
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let pixels = context.data else { return nil }

        // Aspect-fit the artwork into the centre square; the padding stays transparent
        let scale = CGFloat(pixelSize) / CGFloat(max(cgImage.width, cgImage.height))
        let drawWidth = CGFloat(cgImage.width) * scale
        let drawHeight = CGFloat(cgImage.height) * scale
        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(
            x: CGFloat(padding) + (CGFloat(pixelSize) - drawWidth) / 2,
            y: CGFloat(padding) + (CGFloat(pixelSize) - drawHeight) / 2,
            width: drawWidth, height: drawHeight))

        // Box width for a 3-pass approximation of a Gaussian with the given sigma (must be odd)
        var boxSize = UInt32((sqrt(4 * sigma * sigma + 1)).rounded())
        if boxSize % 2 == 0 { boxSize += 1 }

        let byteCount = bytesPerRow * side
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 64)
        defer { scratch.deallocate() }
        var source = vImage_Buffer(data: pixels, height: vImagePixelCount(side), width: vImagePixelCount(side), rowBytes: bytesPerRow)
        var destination = vImage_Buffer(data: scratch, height: vImagePixelCount(side), width: vImagePixelCount(side), rowBytes: bytesPerRow)
        var transparent: [UInt8] = [0, 0, 0, 0]
        for _ in 0..<3 {
            let error = vImageBoxConvolve_ARGB8888(&source, &destination, nil, 0, 0, boxSize, boxSize, &transparent, vImage_Flags(kvImageBackgroundColorFill))
            guard error == kvImageNoError else { return nil }
            swap(&source, &destination)
        }
        // After an odd number of passes the result is in the scratch buffer
        if source.data != pixels {
            memcpy(pixels, source.data, byteCount)
        }

        guard let output = context.makeImage() else { return nil }
        return NSImage(cgImage: output, size: NSSize(width: output.width, height: output.height))
    }

    func averageColor(completion: @escaping (NSColor?) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            let color = self.computeAverageColor()
            DispatchQueue.main.async {
                completion(color)
            }
        }
    }

    /// Computes the average color by letting CoreGraphics scale the image into a tiny
    /// 16×16 buffer, instead of allocating and scanning a full-resolution copy.
    func computeAverageColor() -> NSColor? {
        guard let cgImage = self.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }

        let side = 16
        let totalPixels = side * side

        guard let context = CGContext(data: nil,
                                      width: side,
                                      height: side,
                                      bitsPerComponent: 8,
                                      bytesPerRow: side * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }

        context.interpolationQuality = .medium
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))

        guard let data = context.data else {
            return nil
        }

        let pointer = data.bindMemory(to: UInt32.self, capacity: totalPixels)

        var totalRed: UInt64 = 0
        var totalGreen: UInt64 = 0
        var totalBlue: UInt64 = 0

        for i in 0..<totalPixels {
            let color = pointer[i]
            totalRed += UInt64(color & 0xFF)
            totalGreen += UInt64((color >> 8) & 0xFF)
            totalBlue += UInt64((color >> 16) & 0xFF)
        }

        let averageRed = CGFloat(totalRed) / CGFloat(totalPixels) / 255.0
        let averageGreen = CGFloat(totalGreen) / CGFloat(totalPixels) / 255.0
        let averageBlue = CGFloat(totalBlue) / CGFloat(totalPixels) / 255.0

        let minBrightness: CGFloat = 0.5
        let isNearBlack = averageRed < 0.03 && averageGreen < 0.03 && averageBlue < 0.03

        if isNearBlack {
            // If it's near black, just return a gray color with the minimum brightness
            return NSColor(white: minBrightness, alpha: 1.0)
        }

        var color = NSColor(red: averageRed, green: averageGreen, blue: averageBlue, alpha: 1.0)

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0

        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)

        if brightness < minBrightness {
            // Increase brightness while maintaining hue and reducing saturation
            let saturationScale = brightness / minBrightness
            color = NSColor(hue: hue,
                            saturation: saturation * saturationScale,
                            brightness: minBrightness,
                            alpha: alpha)
        }

        return color
    }
    
}

extension Color {
    func ensureMinimumBrightness(factor: CGFloat) -> Color {
        guard factor >= 0 && factor <= 1 else {
            return self // Return original color if factor is out of bounds
        }
        
        let nsColor = NSColor(self)
        
        // Convert to RGB color space
        guard let rgbColor = nsColor.usingColorSpace(.sRGB) else {
            return self // Return original color if conversion fails
        }
        
        var red: CGFloat = 0
        var green: CGFloat = 0
        var blue: CGFloat = 0
        var alpha: CGFloat = 0
        
        rgbColor.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        
        // Calculate perceived brightness using the formula: (0.299*R + 0.587*G + 0.114*B)
        let perceivedBrightness = (0.2126 * red + 0.7152 * green + 0.0722 * blue)
        
        let scale = factor / perceivedBrightness
        red = min(red * scale, 1.0)
        green = min(green * scale, 1.0)
        blue = min(blue * scale, 1.0)
        
        return Color(red: Double(red), green: Double(green), blue: Double(blue), opacity: Double(alpha))
    }
}
