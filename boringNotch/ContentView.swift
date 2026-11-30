//
//  ContentView.swift
//  boringNotchApp
//
//  Created by Harsh Vardhan Goswami  on 02/08/24
//  Modified by Richard Kunkli on 24/08/2024.
//

import AVFoundation
import Combine
import Defaults
import KeyboardShortcuts
import SwiftUI
import SwiftUIIntrospect

@MainActor
struct ContentView: View {
    @EnvironmentObject var vm: BoringViewModel

    @ObservedObject var coordinator = BoringViewCoordinator.shared
    // @Observable: this view only re-renders for the MusicManager properties it reads
    private let musicManager = MusicManager.shared
    @State private var hoverTask: Task<Void, Never>?
    @State private var isHovering: Bool = false
    @State private var anyDropDebounceTask: Task<Void, Never>?

    @State private var gestureProgress: CGFloat = .zero

    @State private var haptics: Bool = false

    @Namespace var albumArtNamespace

    @Default(.useMusicVisualizer) var useMusicVisualizer

    @Default(.showNotHumanFace) var showNotHumanFace
    // Settings read during rendering. @Default (unlike Defaults[...]) also re-renders when they change.
    @Default(.cornerRadiusScaling) private var cornerRadiusScaling
    @Default(.showPowerStatusNotifications) private var showPowerStatusNotifications
    @Default(.enableShadow) private var enableShadow
    @Default(.enableGestures) private var enableGestures
    @Default(.closeGestureEnabled) private var closeGestureEnabled
    @Default(.inlineHUD) private var inlineHUD
    @Default(.sneakPeekStyles) private var sneakPeekStyles
    @Default(.playerColorTinting) private var playerColorTinting
    @Default(.coloredSpectrogram) private var coloredSpectrogram
    @Default(.boringShelf) private var boringShelf
    @Default(.hardwareClosedStats) private var hardwareClosedStats
    @Default(.showPrivacyIndicators) private var showPrivacyIndicators
    @Default(.showClosedClock) private var showClosedClock
    @Default(.showClosedLyrics) private var showClosedLyrics
    @Default(.notchTheme) private var notchTheme
    @Default(.notchTranslucent) private var notchTranslucent
    private let privacyMonitor = PrivacyIndicatorMonitor.shared
    @Default(.showHardwareWidget) private var showHardwareWidget

    // Shared interactive spring for movement/resizing to avoid conflicting animations
    // Truncated springs: identical curves, but they stop rendering once visually settled
    // (see TruncatedSpring) instead of drawing ~1 s of invisible sub-pixel frames.
    private let animationSpring = Self.hoverSpring
    private static let hoverSpring = Animation.truncatedSpring(response: 0.38, dampingFraction: 0.8)
    private static let openAnimation = Animation.truncatedSpring(response: 0.42, dampingFraction: 0.8)
    private static let closeAnimation = Animation.truncatedSpring(response: 0.45, dampingFraction: 1.0)
    private static let contentTransitionAnimation = Animation.truncatedSpring(duration: 0.35)

    /// Width of the open notch's content: the open notch width minus its horizontal paddings
    /// (corner inset + 12pt on each side), i.e. what the flexible content settles at when open.
    private var openContentWidth: CGFloat {
        let cornerInset = cornerRadiusScaling ? cornerRadiusInsets.opened.top : cornerRadiusInsets.opened.bottom
        return openNotchSize.width - 2 * (cornerInset + 12)
    }

    /// Extra closed-notch width on each side for the camera/mic dots, when any is in use.
    private var privacyInset: CGFloat {
        guard showPrivacyIndicators, vm.notchState == .closed,
              privacyMonitor.cameraInUse || privacyMonitor.microphoneInUse else { return 0 }
        return 12
    }

    /// Closed: always pure black so it blends with the physical notch. Open: the theme colour, or
    /// (opt-in) a blurred translucent material tinted with it.
    @ViewBuilder
    private var notchBackground: some View {
        if vm.notchState == .open && notchTranslucent {
            ZStack {
                Rectangle().fill(.ultraThinMaterial)
                notchTheme.color.opacity(0.55)
            }
        } else {
            vm.notchState == .open ? notchTheme.color : Color.black
        }
    }

    private var isShadowVisible: Bool {
        (vm.notchState == .open || isHovering) && enableShadow
    }

    /// Shape-only shadow layer (see the `.background { notchShadow }` call site).
    /// Zero radius when inactive so no shadow pass is rendered (structure stays stable).
    @ViewBuilder
    private var notchShadow: some View {
        let shadow = currentNotchShape
            .fill(.black)
            .shadow(
                color: isShadowVisible ? .black.opacity(0.7) : .clear,
                radius: isShadowVisible ? (cornerRadiusScaling ? 6 : 4) : 0
            )
        if notchTranslucent {
            // Translucent notch: cut the black fill out of the inside so only the shadow
            // outside the edge remains and the material still shows what's behind it.
            shadow.mask {
                Rectangle()
                    .padding(-40)
                    .overlay { currentNotchShape.fill(.black).blendMode(.destinationOut) }
                    .compositingGroup()
            }
        } else {
            shadow
        }
    }

    private let extendedHoverPadding: CGFloat = 30
    private let zeroHeightHoverPadding: CGFloat = 10

    private var topCornerRadius: CGFloat {
       ((vm.notchState == .open) && cornerRadiusScaling)
                ? cornerRadiusInsets.opened.top
                : cornerRadiusInsets.closed.top
    }

    private var currentNotchShape: NotchShape {
        NotchShape(
            topCornerRadius: topCornerRadius,
            bottomCornerRadius: ((vm.notchState == .open) && cornerRadiusScaling)
                ? cornerRadiusInsets.opened.bottom
                : cornerRadiusInsets.closed.bottom
        )
    }

    /// Opt-in compact hardware stats in the closed notch, shown when Hardware was the last widget.
    private var showsHardwareClosedActivity: Bool {
        hardwareClosedStats && showHardwareWidget && coordinator.openLastTabByDefault
            && coordinator.currentView == .hardware
            && vm.notchState == .closed && !vm.hideOnClosed
            && (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
    }

    /// Current lyric line below the closed notch while the music live activity is showing.
    private var showsClosedLyrics: Bool {
        showClosedLyrics && vm.notchState == .closed && !vm.hideOnClosed
            && musicManager.isPlaying && coordinator.musicLiveActivityEnabled
            && !coordinator.sneakPeek.show && !showsHardwareClosedActivity
    }

    /// Idle clock in the closed notch: nothing playing and no other activity showing.
    private var showsClosedClock: Bool {
        showClosedClock && vm.notchState == .closed && !vm.hideOnClosed
            && !coordinator.expandingView.show
            && !musicManager.isPlaying && musicManager.isPlayerIdle
    }

    private var computedChinWidth: CGFloat {
        var chinWidth: CGFloat = vm.closedNotchSize.width

        if showsHardwareClosedActivity {
            return chinWidth + 2 * HardwareClosedActivity.sideWidth
        }
        if showsClosedClock {
            return chinWidth + 2 * ClosedClockActivity.sideWidth
        }

        if coordinator.expandingView.type == .battery && coordinator.expandingView.show
            && vm.notchState == .closed && showPowerStatusNotifications
        {
            chinWidth = 640
        } else if (!coordinator.expandingView.show || coordinator.expandingView.type == .music)
            && vm.notchState == .closed && (musicManager.isPlaying || !musicManager.isPlayerIdle)
            && coordinator.musicLiveActivityEnabled && !vm.hideOnClosed
        {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
        } else if !coordinator.expandingView.show && vm.notchState == .closed
            && (!musicManager.isPlaying && musicManager.isPlayerIdle) && showNotHumanFace
            && !vm.hideOnClosed
        {
            chinWidth += (2 * max(0, vm.effectiveClosedNotchHeight - 12) + 20)
        }

        return chinWidth
    }

    var body: some View {
        let _ = PerfLog.count("ContentView.body")
        // Calculate scale based on gesture progress only
        let gestureScale: CGFloat = {
            guard gestureProgress != 0 else { return 1.0 }
            let scaleFactor = 1.0 + gestureProgress * 0.01
            return max(0.6, scaleFactor)
        }()
        
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                let mainLayout = NotchLayout()
                    .frame(alignment: .top)
                    .padding(
                        .horizontal,
                        vm.notchState == .open
                        ? cornerRadiusScaling
                        ? (cornerRadiusInsets.opened.top) : (cornerRadiusInsets.opened.bottom)
                        : cornerRadiusInsets.closed.bottom + privacyInset
                    )
                    .padding([.horizontal, .bottom], vm.notchState == .open ? 12 : 0)
                    .background { notchBackground }
                    .overlay(alignment: .trailing) {
                        if privacyInset > 0 {
                            PrivacyDots(camera: privacyMonitor.cameraInUse, microphone: privacyMonitor.microphoneInUse)
                                .padding(.trailing, cornerRadiusInsets.closed.top + 4)
                                .transition(.opacity)
                        }
                    }
                    .clipShape(currentNotchShape)
                    // Shadow drawn from a plain shape behind the content, not from the content itself.
                    // `.shadow` on the content forced SwiftUI to render the whole notch tree offscreen
                    // on every frame of the open/close animation just to compute the shadow.
                    .background { notchShadow }
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(.black)
                            .frame(height: 1)
                            .padding(.horizontal, topCornerRadius)
                    }
                    .padding(
                        .bottom,
                        vm.effectiveClosedNotchHeight == 0 ? 10 : 0
                    )
                
                mainLayout
                    .frame(height: vm.notchState == .open ? vm.notchSize.height : nil)
                    .animation(vm.notchState == .open ? Self.openAnimation : Self.closeAnimation, value: vm.notchState)
                    .animation(.smooth, value: gestureProgress)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        handleHover(hovering)
                    }
                    .onTapGesture {
                        doOpen()
                    }
                    .conditionalModifier(enableGestures) { view in
                        view
                            .panGesture(direction: .down) { translation, phase in
                                handleDownGesture(translation: translation, phase: phase)
                            }
                    }
                    .conditionalModifier(closeGestureEnabled && enableGestures) { view in
                        view
                            .panGesture(direction: .up) { translation, phase in
                                handleUpGesture(translation: translation, phase: phase)
                            }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: .sharingDidFinish)) { _ in
                        if vm.notchState == .open && !isHovering && !vm.isBatteryPopoverActive {
                            hoverTask?.cancel()
                            hoverTask = Task {
                                try? await Task.sleep(for: .milliseconds(100))
                                guard !Task.isCancelled else { return }
                                await MainActor.run {
                                    if self.vm.notchState == .open && !self.isHovering && !self.vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose {
                                        self.vm.close()
                                    }
                                }
                            }
                        }
                    }
                    .onChange(of: vm.notchState) { _, newState in
                        if newState == .closed && isHovering {
                            withAnimation {
                                isHovering = false
                            }
                        }
                    }
                    .onChange(of: vm.isBatteryPopoverActive) {
                        if !vm.isBatteryPopoverActive && !isHovering && vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                            hoverTask?.cancel()
                            hoverTask = Task {
                                try? await Task.sleep(for: .milliseconds(100))
                                guard !Task.isCancelled else { return }
                                await MainActor.run {
                                    if !self.vm.isBatteryPopoverActive && !self.isHovering && self.vm.notchState == .open && !SharingStateManager.shared.preventNotchClose {
                                        self.vm.close()
                                    }
                                }
                            }
                        }
                    }
                    .sensoryFeedback(.alignment, trigger: haptics)
                    .contextMenu {
                        Toggle("Pin Open", isOn: Binding(
                            get: { coordinator.pinnedOpen },
                            set: { pinned in
                                coordinator.pinnedOpen = pinned
                                if pinned { doOpen() }
                            }
                        ))
                        Button("Hide Notch") {
                            coordinator.setNotchHidden(true)
                        }
                        Text("Show again with \(KeyboardShortcuts.getShortcut(for: .toggleNotchHidden)?.description ?? "the Hide / Show shortcut")")
                        Divider()
                        Toggle("Music Live Activity", isOn: $coordinator.musicLiveActivityEnabled)
                        Toggle("Lyrics on Closed Notch", isOn: $showClosedLyrics)
                        Toggle("Clock When Idle", isOn: $showClosedClock)
                        if showHardwareWidget {
                            Toggle("Hardware Stats When Closed", isOn: $hardwareClosedStats)
                        }
                        Divider()
                        Button("Settings") {
                            DispatchQueue.main.async {
                                SettingsWindowController.shared.showWindow()
                            }
                        }
                        .keyboardShortcut(KeyEquivalent(","), modifiers: .command)
                        //                    Button("Edit") { // Doesnt work....
                        //                        let dn = DynamicNotch(content: EditPanelView())
                        //                        dn.toggle()
                        //                    }
                        //                    .keyboardShortcut("E", modifiers: .command)
                    }
                if vm.chinHeight > 0 {
                    Rectangle()
                        .fill(Color.black.opacity(0.01))
                        .frame(width: computedChinWidth, height: vm.chinHeight)
                }
            }
        }
        .padding(.bottom, 8)
        .frame(maxWidth: windowSize.width, maxHeight: windowSize.height, alignment: .top)
        .scaleEffect(
            x: gestureScale,
            y: gestureScale,
            anchor: .top
        )
        .animation(.smooth, value: gestureProgress)
        .background(dragDetector)
        .preferredColorScheme(.dark)
        .environmentObject(vm)
        .onChange(of: vm.anyDropZoneTargeting) { _, isTargeted in
            anyDropDebounceTask?.cancel()

            if isTargeted {
                if vm.notchState == .closed {
                    coordinator.currentView = .shelf
                    doOpen()
                }
                return
            }

            anyDropDebounceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }

                if vm.dropEvent {
                    vm.dropEvent = false
                    return
                }

                vm.dropEvent = false
                if !SharingStateManager.shared.preventNotchClose {
                    vm.close()
                }
            }
        }
    }

    @ViewBuilder
    func NotchLayout() -> some View {
        VStack(alignment: .leading) {
            VStack(alignment: .leading) {
                if coordinator.helloAnimationRunning {
                    Spacer()
                    HelloAnimation(onFinish: {
                        vm.closeHello()
                    }).frame(
                        width: getClosedNotchSize().width,
                        height: 80
                    )
                    .padding(.top, 40)
                    Spacer()
                } else {
                    if coordinator.expandingView.type == .battery && coordinator.expandingView.show
                        && vm.notchState == .closed && showPowerStatusNotifications
                    {
                        BatteryNotificationView(closedNotchWidth: vm.closedNotchSize.width)
                            .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
                      } else if coordinator.sneakPeek.show && inlineHUD && (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && vm.notchState == .closed {
                          InlineHUD(type: $coordinator.sneakPeek.type, value: $coordinator.sneakPeek.value, icon: $coordinator.sneakPeek.icon, hoverAnimation: $isHovering, gestureProgress: $gestureProgress)
                              .transition(.opacity)
                      } else if showsHardwareClosedActivity {
                          HardwareClosedActivity(closedNotchWidth: vm.closedNotchSize.width, height: vm.effectiveClosedNotchHeight)
                      } else if (!coordinator.expandingView.show || coordinator.expandingView.type == .music) && vm.notchState == .closed && (musicManager.isPlaying || !musicManager.isPlayerIdle) && coordinator.musicLiveActivityEnabled && !vm.hideOnClosed {
                          MusicLiveActivity()
                              .frame(alignment: .center)
                      } else if showsClosedClock {
                          ClosedClockActivity(closedNotchWidth: vm.closedNotchSize.width, height: vm.effectiveClosedNotchHeight)
                      } else if !coordinator.expandingView.show && vm.notchState == .closed && (!musicManager.isPlaying && musicManager.isPlayerIdle) && showNotHumanFace && !vm.hideOnClosed  {
                          BoringFaceAnimation()
                       } else if vm.notchState == .open {
                           BoringHeader()
                               .frame(width: openContentWidth, height: max(24, vm.effectiveClosedNotchHeight))
                               .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
                       } else {
                           Rectangle().fill(.clear).frame(width: vm.closedNotchSize.width - 20, height: vm.effectiveClosedNotchHeight)
                       }

                      if showsClosedLyrics {
                          ClosedLyricsLine(width: vm.closedNotchSize.width + 2 * max(0, vm.effectiveClosedNotchHeight - 12) + 8)
                              .padding(.bottom, 8)
                              .transition(.opacity)
                      }

                      if coordinator.sneakPeek.show {
                          if (coordinator.sneakPeek.type != .music) && (coordinator.sneakPeek.type != .battery) && !inlineHUD && vm.notchState == .closed {
                              SystemEventIndicatorModifier(
                                  eventType: $coordinator.sneakPeek.type,
                                  value: $coordinator.sneakPeek.value,
                                  icon: $coordinator.sneakPeek.icon,
                                  sendEventBack: { newVal in
                                      switch coordinator.sneakPeek.type {
                                      case .volume:
                                          VolumeManager.shared.setAbsolute(Float32(newVal))
                                      case .brightness:
                                          BrightnessManager.shared.setAbsolute(value: Float32(newVal))
                                      default:
                                          break
                                      }
                                  }
                              )
                              .padding(.bottom, 10)
                              .padding(.leading, 4)
                              .padding(.trailing, 8)
                          }
                          // Old sneak peek music
                          else if coordinator.sneakPeek.type == .music {
                              if vm.notchState == .closed && !vm.hideOnClosed && sneakPeekStyles == .standard {
                                  HStack(alignment: .center) {
                                      Image(systemName: "music.note")
                                      GeometryReader { geo in
                                          MarqueeText(musicManager.songTitle + " - " + musicManager.artistName,  textColor: playerColorTinting ? Color(nsColor: musicManager.avgColor).ensureMinimumBrightness(factor: 0.6) : .gray, minDuration: 1, frameWidth: geo.size.width)
                                      }
                                  }
                                  .foregroundStyle(.gray)
                                  .padding(.bottom, 10)
                              }
                          }
                      }
                  }
              }
              .conditionalModifier((coordinator.sneakPeek.show && (coordinator.sneakPeek.type == .music) && vm.notchState == .closed && !vm.hideOnClosed && sneakPeekStyles == .standard) || (coordinator.sneakPeek.show && (coordinator.sneakPeek.type != .music) && (vm.notchState == .closed))) { view in
                  view
                      .fixedSize()
              }
              .zIndex(2)
            if vm.notchState == .open {
                VStack {
                    // Fall back to Home if the selected widget was disabled in Settings
                    let page = coordinator.currentView.isEnabled ? coordinator.currentView : .home
                    Group {
                        switch page {
                        case .home:
                            NotchHomeView(albumArtNamespace: albumArtNamespace)
                        case .shelf:
                            ShelfView()
                        case .weather:
                            WeatherWidgetView(width: openContentWidth)
                        case .hardware:
                            HardwareWidgetView(width: openContentWidth)
                        }
                    }
                    .id(page)
                    // Short directional slide between widgets: offset + opacity are render-only, no relayout
                    .transition(.asymmetric(
                        insertion: .offset(x: 24 * coordinator.pageDirection).combined(with: .opacity),
                        removal: .offset(x: -24 * coordinator.pageDirection).combined(with: .opacity)
                    ))
                }
                // Two-finger horizontal swipe switches widgets; only installed while open
                .background(WidgetSwipeMonitor())
                // Fixed final width: the notch padding animates during open/close, and without this
                // every frame proposed a new width and re-ran layout for the whole open view.
                .frame(width: openContentWidth, alignment: .top)
                .transition(
                    .scale(scale: 0.8, anchor: .top)
                    .combined(with: .opacity)
                    .animation(Self.contentTransitionAnimation)
                )
                .zIndex(1)
                .allowsHitTesting(vm.notchState == .open)
                .opacity(gestureProgress != 0 ? 1.0 - min(abs(gestureProgress) * 0.1, 0.3) : 1.0)
            }
        }
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], delegate: GeneralDropTargetDelegate(isTargeted: $vm.generalDropTargeting))
    }

    @ViewBuilder
    func BoringFaceAnimation() -> some View {
        HStack {
            HStack {
                Rectangle()
                    .fill(.clear)
                    .frame(
                        width: max(0, vm.effectiveClosedNotchHeight - 12),
                        height: max(0, vm.effectiveClosedNotchHeight - 12)
                    )
                Rectangle()
                    .fill(.black)
                    .frame(width: vm.closedNotchSize.width - 20)
                MinimalFaceFeatures()
            }
        }.frame(
            height: vm.effectiveClosedNotchHeight,
            alignment: .center
        )
    }

    @ViewBuilder
    func MusicLiveActivity() -> some View {
        let _ = PerfLog.count("ContentView.musicLiveActivity")
        HStack {
            Image(nsImage: musicManager.albumArt)
                .resizable()
                .clipped()
                .clipShape(
                    RoundedRectangle(
                        cornerRadius: MusicPlayerImageSizes.cornerRadiusInset.closed)
                )
                .matchedGeometryEffect(id: "albumArt", in: albumArtNamespace)
                .frame(
                    width: max(0, vm.effectiveClosedNotchHeight - 12),
                    height: max(0, vm.effectiveClosedNotchHeight - 12)
                )

            Rectangle()
                .fill(.black)
                .overlay(
                    HStack(alignment: .top) {
                        if coordinator.expandingView.show
                            && coordinator.expandingView.type == .music
                        {
                            MarqueeText(
                                musicManager.songTitle,
                                textColor: coloredSpectrogram
                                    ? Color(nsColor: musicManager.avgColor) : Color.gray,
                                minDuration: 0.4,
                                frameWidth: 100
                            )
                            .opacity(
                                (coordinator.expandingView.show
                                    && sneakPeekStyles == .inline)
                                    ? 1 : 0
                            )
                            Spacer(minLength: vm.closedNotchSize.width)
                            // Song Artist
                            Text(musicManager.artistName)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .foregroundStyle(
                                    coloredSpectrogram
                                        ? Color(nsColor: musicManager.avgColor)
                                        : Color.gray
                                )
                                .opacity(
                                    (coordinator.expandingView.show
                                        && coordinator.expandingView.type == .music
                                        && sneakPeekStyles == .inline)
                                        ? 1 : 0
                                )
                        }
                    }
                )
                .frame(
                    width: (coordinator.expandingView.show
                        && coordinator.expandingView.type == .music
                        && sneakPeekStyles == .inline)
                        ? 380
                        : vm.closedNotchSize.width
                            + -cornerRadiusInsets.closed.top
                )

            HStack {
                if useMusicVisualizer {
                    Rectangle()
                        .fill(
                            coloredSpectrogram
                                ? Color(nsColor: musicManager.avgColor).gradient
                                : Color.gray.gradient
                        )
                        .frame(width: 50, alignment: .center)
                        .matchedGeometryEffect(id: "spectrum", in: albumArtNamespace)
                        .mask {
                            AudioSpectrumView(isPlaying: musicManager.isPlaying)
                                .frame(width: 16, height: 12)
                        }
                } else {
                    LottieAnimationContainer(isPlaying: musicManager.isPlaying)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(
                width: max(
                    0,
                    vm.effectiveClosedNotchHeight - 12
                        + gestureProgress / 2
                ),
                height: max(
                    0,
                    vm.effectiveClosedNotchHeight - 12
                ),
                alignment: .center
            )
        }
        .frame(
            height: vm.effectiveClosedNotchHeight,
            alignment: .center
        )
    }

    @ViewBuilder
    var dragDetector: some View {
        if boringShelf && vm.notchState == .closed {
            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        .onDrop(of: [.fileURL, .url, .utf8PlainText, .plainText, .data], isTargeted: $vm.dragDetectorTargeting) { providers in
            vm.dropEvent = true
            ShelfStateViewModel.shared.load(providers)
            return true
        }
        } else {
            EmptyView()
        }
    }

    private func doOpen() {
        withAnimation(animationSpring) {
            vm.open()
        }
    }

    // MARK: - Hover Management

    private func handleHover(_ hovering: Bool) {
        if coordinator.firstLaunch { return }
        hoverTask?.cancel()
        
        if hovering {
            withAnimation(animationSpring) {
                isHovering = true
            }
            
            if vm.notchState == .closed && Defaults[.enableHaptics] {
                haptics.toggle()
            }
            
            guard vm.notchState == .closed,
                  !coordinator.sneakPeek.show,
                  Defaults[.openNotchOnHover] else { return }
            
            hoverTask = Task {
                try? await Task.sleep(for: .seconds(Defaults[.minimumHoverDuration]))
                guard !Task.isCancelled else { return }
                
                await MainActor.run {
                    guard self.vm.notchState == .closed,
                          self.isHovering,
                          !self.coordinator.sneakPeek.show else { return }
                    
                    self.doOpen()
                }
            }
        } else {
            hoverTask = Task {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
                
                await MainActor.run {
                    withAnimation(animationSpring) {
                        self.isHovering = false
                    }
                    
                    if self.vm.notchState == .open && !self.vm.isBatteryPopoverActive && !SharingStateManager.shared.preventNotchClose
                        && !self.coordinator.pinnedOpen {
                        self.vm.close()
                    }
                }
            }
        }
    }

    // MARK: - Gesture Handling

    private func handleDownGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .closed else { return }

        if phase == .ended {
            withAnimation(animationSpring) { gestureProgress = .zero }
            return
        }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * 20
        }

        if translation > Defaults[.gestureSensitivity] {
            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
            doOpen()
        }
    }

    private func handleUpGesture(translation: CGFloat, phase: NSEvent.Phase) {
        guard vm.notchState == .open && !vm.isHoveringCalendar else { return }

        withAnimation(animationSpring) {
            gestureProgress = (translation / Defaults[.gestureSensitivity]) * -20
        }

        if phase == .ended {
            withAnimation(animationSpring) {
                gestureProgress = .zero
            }
        }

        if translation > Defaults[.gestureSensitivity] {
            withAnimation(animationSpring) {
                isHovering = false
            }
            if !SharingStateManager.shared.preventNotchClose { 
                gestureProgress = .zero
                coordinator.pinnedOpen = false
                vm.close()
            }

            if Defaults[.enableHaptics] {
                haptics.toggle()
            }
        }
    }
}

/// Static camera (green) / microphone (orange) dots. Deliberately not pulsing: a repeating
/// animation would render frames continuously for as long as a call or recording lasts.
private struct PrivacyDots: View {
    let camera: Bool
    let microphone: Bool

    var body: some View {
        VStack(spacing: 3) {
            if camera {
                Circle().fill(Color.green).frame(width: 6, height: 6)
            }
            if microphone {
                Circle().fill(Color.orange).frame(width: 6, height: 6)
            }
        }
    }
}

/// Battery status shown in the closed notch. Kept as its own view so battery level changes
/// only re-render this view rather than the whole notch.
private struct BatteryNotificationView: View {
    @ObservedObject private var batteryModel = BatteryStatusViewModel.shared
    let closedNotchWidth: CGFloat

    var body: some View {
        let _ = PerfLog.count("BatteryNotification.body")
        HStack(spacing: 0) {
            HStack {
                Text(batteryModel.statusText)
                    .font(.subheadline)
                    .foregroundStyle(.white)
            }

            Rectangle()
                .fill(.black)
                .frame(width: closedNotchWidth + 10)

            HStack {
                BoringBatteryView(
                    batteryWidth: 30,
                    isCharging: batteryModel.isCharging,
                    isInLowPowerMode: batteryModel.isInLowPowerMode,
                    isPluggedIn: batteryModel.isPluggedIn,
                    levelBattery: batteryModel.levelBattery,
                    isForNotification: true
                )
            }
            .frame(width: 76, alignment: .trailing)
        }
    }
}

struct FullScreenDropDelegate: DropDelegate {
    @Binding var isTargeted: Bool
    let onDrop: () -> Void

    func dropEntered(info _: DropInfo) {
        isTargeted = true
    }

    func dropExited(info _: DropInfo) {
        isTargeted = false
    }

    func performDrop(info _: DropInfo) -> Bool {
        isTargeted = false
        onDrop()
        return true
    }

}

struct GeneralDropTargetDelegate: DropDelegate {
    @Binding var isTargeted: Bool

    func dropEntered(info: DropInfo) {
        isTargeted = true
    }

    func dropExited(info: DropInfo) {
        isTargeted = false
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        return DropProposal(operation: .cancel)
    }

    func performDrop(info: DropInfo) -> Bool {
        return false
    }
}

#Preview {
    let vm = BoringViewModel()
    vm.open()
    return ContentView()
        .environmentObject(vm)
        .frame(width: vm.notchSize.width, height: vm.notchSize.height)
}
