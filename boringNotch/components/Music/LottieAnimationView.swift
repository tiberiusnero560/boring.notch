//
//  LottieAnimationContainer.swift
//  boringNotch
//
//  Created by Richard Kunkli on 2024. 10. 29..
//

import SwiftUI
import Defaults

struct LottieAnimationContainer: View {
    @Default(.selectedVisualizer) var selectedVisualizer
    /// Pauses the animation when nothing is playing
    var isPlaying: Bool = true

    private static let defaultVisualizerURL = URL(string: "https://assets9.lottiefiles.com/packages/lf20_mniampqn.json")!

    var body: some View {
        if let selectedVisualizer {
            LottieView(url: selectedVisualizer.url, speed: selectedVisualizer.speed, loopMode: .loop, isPlaying: isPlaying)
        } else {
            LottieView(url: Self.defaultVisualizerURL, speed: 1.0, loopMode: .loop, isPlaying: isPlaying)
        }
    }
}

#Preview {
    LottieAnimationContainer()
}
