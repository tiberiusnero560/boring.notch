//
//  MarqueeTextView.swift
//  boringNotch
//
//  Created by Richard Kunkli on 08/08/2024.
//

import SwiftUI

struct SizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        value = nextValue()
    }
}

struct MeasureSizeModifier: ViewModifier {
    func body(content: Content) -> some View {
        content.background(GeometryReader { geometry in
            Color.clear.preference(key: SizePreferenceKey.self, value: geometry.size)
        })
    }
}

/// Horizontally scrolling text for strings wider than `frameWidth`.
///
/// Scrolling is driven by a `TimelineView` capped at 30 fps (instead of a `repeatForever`
/// animation, which renders at the display's full refresh rate, up to 120 Hz) and is
/// fully paused when the text fits.
struct MarqueeText: View {
    let text: String
    let font: Font
    let nsFont: NSFont.TextStyle
    let textColor: Color
    let backgroundColor: Color
    let minDuration: Double
    let frameWidth: CGFloat

    @State private var textWidth: CGFloat = 0
    @State private var scrollStart: Date = .now

    private static let spacing: CGFloat = 20
    /// Scroll speed in points per second
    private static let speed: CGFloat = 30
    private static let frameInterval: TimeInterval = 1.0 / 30.0

    init(_ text: String, font: Font = .body, nsFont: NSFont.TextStyle = .body, textColor: Color = .primary, backgroundColor: Color = .clear, minDuration: Double = 3.0, frameWidth: CGFloat = 200) {
        self.text = text
        self.font = font
        self.nsFont = nsFont
        self.textColor = textColor
        self.backgroundColor = backgroundColor
        self.minDuration = minDuration
        self.frameWidth = frameWidth
    }

    private var needsScrolling: Bool {
        textWidth > frameWidth
    }

    private var lineHeight: CGFloat {
        MarqueeFontMetrics.pointSize(for: nsFont) * 1.3
    }

    var body: some View {
        let scrolling = needsScrolling
        TimelineView(.animation(minimumInterval: Self.frameInterval, paused: !scrolling)) { context in
            let _ = scrolling ? PerfLog.count("Marquee.frame") : ()
            HStack(spacing: Self.spacing) {
                Text(text)
                    .modifier(MeasureSizeModifier())
                Text(text)
                    .opacity(scrolling ? 1 : 0)
            }
            .font(font)
            .foregroundColor(textColor)
            .fixedSize(horizontal: true, vertical: false)
            .offset(x: scrolling ? offset(at: context.date) : 0)
            .background(backgroundColor)
            .frame(width: frameWidth, alignment: .leading)
            .clipped()
        }
        .frame(width: frameWidth, height: lineHeight, alignment: .leading)
        .onPreferenceChange(SizePreferenceKey.self) { size in
            if size.width != textWidth {
                textWidth = size.width
                scrollStart = .now
            }
        }
        .onChange(of: text) {
            scrollStart = .now
        }
    }

    /// Offset after an initial pause of `minDuration`, then a continuous loop.
    private func offset(at date: Date) -> CGFloat {
        let elapsed = date.timeIntervalSince(scrollStart) - minDuration
        guard elapsed > 0 else { return 0 }
        let period = textWidth + Self.spacing
        let distance = CGFloat(elapsed) * Self.speed
        return -distance.truncatingRemainder(dividingBy: period)
    }
}

/// Caches preferred font sizes so they aren't re-resolved on every view init.
private enum MarqueeFontMetrics {
    private static var cache: [NSFont.TextStyle: CGFloat] = [:]

    static func pointSize(for style: NSFont.TextStyle) -> CGFloat {
        if let size = cache[style] { return size }
        let size = NSFont.preferredFont(forTextStyle: style).pointSize
        cache[style] = size
        return size
    }
}
