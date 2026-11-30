//
//  ClosedLyricsLine.swift
//  boringNotch
//
//  Current synced lyric line below the closed notch (opt-in).
//

import CoreAudio
import Defaults
import SwiftUI

/// Re-renders only when a new lyric line starts (LyricsSchedule), not on a fixed timer.
/// Falls back to the song title when there are no synced lyrics.
struct ClosedLyricsLine: View {
    let width: CGFloat
    private let musicManager = MusicManager.shared
    @Default(.playerColorTinting) private var playerColorTinting

    var body: some View {
        TimelineView(LyricsSchedule(
            lineTimes: musicManager.isPlaying ? musicManager.syncedLyrics.map(\.time) : [],
            elapsedTime: musicManager.elapsedTime + musicManager.lyricsOffset,
            timestampDate: musicManager.timestampDate,
            playbackRate: musicManager.playbackRate
        )) { timeline in
            let _ = PerfLog.count("ClosedLyrics.tick")
            // Looked up once per tick (it was computed twice: for the text and for `.id`)
            let currentLine = line(at: timeline.date)
            HStack(spacing: 6) {
                Image(systemName: "music.note")
                    .font(.system(size: 10))
                    .foregroundStyle(.gray)
                MarqueeText(
                    currentLine,
                    font: .system(size: 12, weight: .medium),
                    nsFont: .caption1,
                    textColor: playerColorTinting
                        ? Color(nsColor: musicManager.avgColor).ensureMinimumBrightness(factor: 0.6)
                        : .white.opacity(0.85),
                    minDuration: 1,
                    frameWidth: width - 22
                )
                .id(currentLine)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
            .frame(width: width, alignment: .leading)
        }
    }

    private func line(at date: Date) -> String {
        if !musicManager.syncedLyrics.isEmpty {
            let text = musicManager.lyricLine(at: musicManager.estimatedPlaybackPosition(at: date) + musicManager.lyricsOffset)
            if !text.isEmpty { return text }
        }
        return musicManager.songTitle
    }
}

/// Default audio output transport, used to pick the Bluetooth lyrics offset.
enum AudioOutputInfo {
    static func isBluetoothOutput() -> Bool {
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID) == noErr else { return false }

        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        address.mSelector = kAudioDevicePropertyTransportType
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }
}
