# Boring Notch — Performance & Resource Optimization Report

**Scope:** CPU, wakeups, animations, scheduling, memory, and profiling methodology.
**Goal:** Make Boring Notch use as few resources as possible as an always-running background app, and optimize its two modes separately:

1. **Closed (idle) mode.** This is about 99% of the app's lifetime. It shows a small live activity (album art and visualizer, or the face) or nothing at all. **Target: zero app wakeups while nothing changes, and a very small footprint.**
2. **Open (expanded) mode.** This is short and interactive. It covers the music player, calendar, shelf, webcam and tab switching. **Target: smooth 120 Hz animation while open, and no work left running after it closes.**

All line references are from `main` at `b7611bb`.

---

## 0. Executive summary: the top 10 fixes

| # | Issue | Mode | Impact | Effort |
|---|---|---|---|---|
| 1 | `MinimalFaceFeatures` adds a **new repeating `Timer` every time it appears**, and never invalidates it (`AnimatedFace.swift:49`) | Closed | High. Wakeups and redraws grow without bound over the session | XS |
| 2 | `MusicManager` sets `timestampDate` on **every** playback update, whether or not it changed (`MusicManager.swift:291`). That invalidates every view observing `MusicManager`, including the root `ContentView` | Both | High | XS |
| 3 | `ContentView` observes 6 singletons (`ContentView.swift:18-25`), so any published change anywhere re-evaluates the **whole notch tree**. `VolumeManager` and `BrightnessManager` are observed but never read in `body` | Both | High | M |
| 4 | Album art is decoded and kept at **full resolution**. Apple Music artwork is often 1000–3000 px, which is 4–36 MB decoded, while it is shown at 20 pt and 90 pt. `averageColor` also scans every pixel and allocates a second full-size buffer | Both | High (memory) | S |
| 5 | Hovering to open calls `MusicManager.forceUpdate()`, which for Apple Music runs AppleScript that **transfers the full artwork bytes from Music.app on every open**. Every `com.apple.Music.playerInfo` notification does the same | Open | High (CPU and IPC) | S |
| 6 | Visualizer runs on a 0.3 s `Timer` in the app process (`MusicVisualizer.swift:59`). The Lottie alternative **downloads its JSON from lottiefiles.com** and keeps animating on the main thread | Closed | Medium–High | S |
| 7 | Lyrics are fetched (network and AppleScript) on **every track change**, even if the notch is never opened (`MusicManager.swift:236`) | Closed | Medium | XS |
| 8 | Open player: a 10 Hz `TimelineView` that keeps ticking while paused, a 4 Hz lyrics `TimelineView`, `repeatForever` marquees, `.drawingGroup()`, and 3 large Gaussian blurs over full-resolution artwork | Open | High (GPU and CPU while open) | M |
| 9 | NowPlaying stream parser: creates an `ISO8601DateFormatter` and a `JSONDecoder` per line, and does O(n²) buffer re-slicing on large base64 artwork lines (`NowPlayingController.swift:278, 382-384, 399`) | Both | Medium | S |
| 10 | Unbounded or oversized caches: `ThumbnailService` dictionary (never cleared), 50 MB in-memory `URLCache`, the settings window's SwiftUI tree kept alive forever after first open | Both | Medium (memory) | S |

Fix #1 to #3 first. They are small edits and probably account for most idle CPU (to be confirmed with the measurements in §6).

---

## 1. Architecture: what runs all the time

```
AppDelegate
 ├─ BoringNotchSkyLightWindow (640×210 pt, always this size) ── NSHostingView(ContentView)
 ├─ DragDetector (3 global NSEvent monitors: mouseDown/dragged/up)
 ├─ MediaKeyInterceptor (CGEvent tap on main run loop, if HUD replacement on)
 ├─ MusicManager ── active controller:
 │     NowPlaying  → /usr/bin/perl mediaremote-adapter.pl (child process, JSON lines over a pipe)
 │     AppleMusic  → DistributedNotification → AppleScript (incl. artwork) per event
 │     Spotify     → DistributedNotification → AppleScript + HTTP artwork
 │     YouTubeMusic→ WebSocket, falls back to 2 s Timer polling
 ├─ BatteryActivityManager (IOPS run-loop source)  ✔ event-driven
 ├─ VolumeManager (CoreAudio property listeners)  ✔ event-driven
 ├─ FullscreenMediaDetector (MacroVisionKit, space-change notifications) ✔ event-driven
 ├─ Sparkle updater
 └─ (closed-state views) MusicLiveActivity: AudioSpectrum timer OR Lottie; or face Timer(s)
```

**Good:** most system integration (battery, volume, full-screen detection, Apple Music and Spotify change detection) is already notification-driven, not polled. The idle cost comes mostly from **SwiftUI invalidation fan-out**, **app-side animation timers**, and **oversized images**.

---

## 2. Closed (idle) mode

The rule for this mode: **when nothing visible changes, the process should not wake up.** Check it with Activity Monitor's *Idle Wake Ups* column and the Power Profiler (§6). Target: under 1 wakeup/s with music paused, and only render-server activity (no app CPU) with music playing.

### 2.1 Face animation timer leak (critical)

`components/AnimatedFace.swift:43-59`

```swift
.onAppear { startBlinking() }
func startBlinking() {
    Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { _ in ... }   // never stored, never invalidated
}
```

Each time the face appears (every close, every time music becomes idle, every hide and show), it adds **another** repeating timer that the run loop keeps alive forever. After a day of use there can be hundreds of timers. Each one fires 2 animated state changes every 3 s, against views that may no longer exist.

**Fix:** use a structured task, which SwiftUI cancels when the view disappears.

```swift
.task {
    while !Task.isCancelled {
        try? await Task.sleep(for: .seconds(3))
        withAnimation(.spring(duration: 0.2)) { isBlinking = true }
        try? await Task.sleep(for: .milliseconds(100))
        withAnimation(.spring(duration: 0.2)) { isBlinking = false }
    }
}
```

Better still for idle cost: use a `PhaseAnimator` or `keyframeAnimator` with a long delay. Or drop the blink entirely, and let the face be static, when `ProcessInfo.processInfo.isLowPowerModeEnabled` is set or the display is asleep.

### 2.2 Over-publishing from `MusicManager`

`managers/MusicManager.swift:291`

```swift
self.timestampDate = state.lastUpdated   // unconditional
```

`@Published` fires `objectWillChange` on **every assignment**, even when the value is equal. Every update from the controller therefore invalidates:
`ContentView`, `AlbumArtView`, `MusicControlsView`, `VolumeControlView`, `FavoriteControlButton`, and anything else holding `@ObservedObject MusicManager.shared`.

Other spots with the same problem:
- `updateFromPlaybackState` assigns up to ~12 published properties one at a time. Each is a separate `objectWillChange`. SwiftUI coalesces them within a run-loop turn, but each one still runs Combine sinks such as `onReceive(musicManager.$volume)`.
- `withAnimation(.smooth)` wraps `isPlaying` (`MusicManager.swift:187`) and `albumArt` (`:558`). This forces animation transactions onto **every** dependent view, including ones that are not visible.
- `triggerFlipAnimation` publishes `isFlipping` twice per track change, and nothing in the closed view uses it.

**Fixes:**
1. Guard it: `if state.lastUpdated != timestampDate { timestampDate = state.lastUpdated }`.
2. **Migrate `MusicManager` to `@Observable`** (macOS 14+). With Observation, a view re-renders only when a property **it actually read** changes. The closed `MusicLiveActivity` reads only `albumArt`, `avgColor`, `isPlaying`, and the title and artist when expanded, so `elapsedTime` and `timestampDate` updates would no longer reach it. This is the largest structural win.
3. Split playback-position state (`elapsedTime`, `timestampDate`, `playbackRate`) into its own small observable object that only the open-state slider reads.

### 2.3 Root view observes too much

`ContentView.swift:18-25`

```swift
@ObservedObject var webcamManager = WebcamManager.shared
@ObservedObject var coordinator   = BoringViewCoordinator.shared
@ObservedObject var musicManager  = MusicManager.shared
@ObservedObject var batteryModel  = BatteryStatusViewModel.shared
@ObservedObject var brightnessManager = BrightnessManager.shared   // not read in body
@ObservedObject var volumeManager     = VolumeManager.shared        // not read in body
```

Each volume key press, brightness change, battery tick, or webcam state change re-evaluates the entire `ContentView.body`. That includes `NotchLayout()`, the clip shape, the shadow, and every `Defaults[...]` read (32 of them in this file). `NotchLayout()` and `MusicLiveActivity()` are `@ViewBuilder` **functions**, not separate `View` structs, so SwiftUI cannot skip them when their own inputs are unchanged.

**Fixes:**
- Remove `brightnessManager`, `volumeManager` and `webcamManager` from `ContentView`. Callbacks can use `.shared` directly, as they already do.
- Extract `NotchLayout`, `MusicLiveActivity`, `BoringFaceAnimation`, the battery notification, and the open content into **separate `View` structs**, each observing only what it needs. Pass small `Equatable` values down rather than whole managers.
- Replace `Defaults[.x]` reads in `body` with `@Default(.x)` (already used for `useMusicVisualizer`). Each `Defaults[]` read is a `UserDefaults` lookup plus a bridge or decode. Reading it in `body` also means the view does **not** update when the setting changes, so this fixes a correctness problem as well.
- Once on `@Observable` (§2.2), much of this fan-out disappears automatically.

To verify, add `let _ = Self._printChanges()` temporarily at the top of `ContentView.body` and the extracted views. With music playing and the notch closed, the console should be quiet between track changes.

### 2.4 Visualizer: move the animation into the render server

`components/Music/MusicVisualizer.swift:57-87`

The 0.3 s repeating `Timer` wakes the **app** about 3.3×/s to build 4 new `CABasicAnimation`s with random targets. The comment-free `preferredFrameRateRange = 24` is good, but the app-side wakeups are not needed.

**Fix:** generate one long `CAKeyframeAnimation` per bar once, with about 20–40 precomputed random values, `repeatCount = .infinity`, and a different `timeOffset` per bar. Core Animation then runs it entirely in the render server, with **zero app wakeups** while playing. Also:
- Pause it (`layer.speed = 0`) when the window is occluded (`NSWindow.didChangeOcclusionStateNotification`), when the screen locks (already observed in `AppDelegate`), or when the display sleeps (`NSWorkspace.screensDidSleepNotification`).
- Remove `isRemovedOnCompletion = false` and `fillMode = .forwards`. They keep stale animations attached.
- The SwiftUI `.mask { AudioSpectrumView }` over a gradient `Rectangle`, plus `matchedGeometryEffect`, forces an offscreen pass. Instead, set the bar `fillColor` directly from `avgColor` and drop the mask.

**Lottie alternative** (`LottieAnimationView.swift:15`, `LottieView.swift:37`):
- The default visualizer is loaded **from the network** (`https://assets9.lottiefiles.com/...json`) every time the view is created. The closed live activity is rebuilt on every close, which means repeated network requests and JSON parsing. **Bundle the JSON** in the app, or cache it on disk once.
- Lottie animations update on the main thread at display refresh rate (up to 120 Hz on ProMotion) unless the Core Animation rendering engine is used. Set `LottieConfiguration(renderingEngine: .coreAnimation)` so playback runs in the render server, and stop playback (`animationView.pause()`) when not playing or when occluded. `updateNSView` currently calls `play()` regardless of `musicManager.isPlaying`.
- Lottie is a large framework. If the only use is one small visualizer, consider replacing it with the Core Animation bars above, which cuts binary size and launch memory.

### 2.5 Lazy work that should not run in closed mode

| Work | Where | Fix |
|---|---|---|
| Lyrics network fetch and Apple Music lyrics AppleScript on **every track change** | `MusicManager.swift:236, 344` | Fetch lazily on first `open()` for the current track. Cache by `(title, artist)`. Skip when `enableLyrics` is off (already checked) **or** the notch is closed |
| `parseLRC` compiles an `NSRegularExpression` **per line** | `MusicManager.swift:469-470` | Hoist it to a `static let` |
| Average color computed on every artwork change | `MusicManager.swift:560` | Fine to keep, but compute it on a 32×32 thumbnail (§4.1) |
| `forceUpdate()` on every `open()` | `BoringViewModel.swift:197` | Throttle it (for example, skip if updated in the last 2 s). For Apple Music, do not fetch artwork in this path (§3.4) |
| Sparkle automatic update checks | `boringNotchApp.swift:24` | Fine. Make sure the interval is about 1 day, not lower |

### 2.6 NowPlaying stream parsing

`MediaControllers/NowPlayingController.swift`

- **`ISO8601DateFormatter()` per message** (`:278`). Formatters are expensive to create. Use a `static let`.
- **`JSONDecoder()` per line** (`:399`). Reuse one instance.
- **Buffer handling** (`:379-389`). Each chunk is converted to `String` and appended. For each newline, the code copies `buffer[range.upperBound...]` into a new `String`. Artwork lines are base64 strings of hundreds of KB that arrive in about 64 KB pipe reads, so `range(of: "\n")` rescans the whole growing buffer on every chunk. That is quadratic. **Fix:** keep a `Data` buffer, search for `0x0A` with `firstIndex(of:)` starting from the last scanned offset, and decode `JSONDecoder().decode(T.self, from: lineData)` directly. That avoids both String round-trips.
- Artwork travels as **base64 → `String` → `Data` → `NSImage`**, and copies are held in `PlaybackState.artwork` (controller), `MusicManager.artworkData`, and the decoded image. Keep only a hash or identity of the artwork (for example `artwork.hashValue` or the count plus a prefix) for change detection, and drop the `Data` once it has been decoded and downsampled.
- `lastMusicItem` (`:58`) is unused. Remove it.
- The **perl child process** is a separate always-on process with its own RSS (typically about 10–20 MB) and its own wakeups. That cost is not in the app's own numbers but counts toward system resources. Check whether `mediaremote-adapter` can run in-process or as a smaller native helper. At minimum, confirm the stream only emits on changes. It appears to send diffs, which is good.

### 2.7 Window and compositing in closed mode

`ContentView.swift:91-215`, `boringNotchApp.swift:235`

- The window is always **640×210 pt** (about 1280×420 px at 2×, roughly 2 MB per backing buffer) and is transparent. WindowServer composites this whole area even though the visible notch is about 200×32 pt. That is acceptable for smooth springs, but it is worth trying to **shrink the window when closed**, for example to closed-notch size plus hover padding, and grow it just before `open()`. Measure it. If the resize causes jank, keep the current approach.
- `.compositingGroup()` and `.scaleEffect(...)` on the root (`:207-212`) force the **whole tree** into an offscreen layer. Apply `scaleEffect` only while `gestureProgress != 0` (for example with the existing `conditionalModifier`), and drop `compositingGroup` when it is not needed.
- `.shadow(color: ... ? .black.opacity(0.7) : .clear, ...)` (`:111`) is **always applied**. A shadow with a clear color still costs an offscreen render pass on content changes. Apply the modifier conditionally only when open or hovering with shadows enabled.
- `.conditionalModifier(true) { ... }` (`:122`) does nothing as a wrapper. Simplify it.
- `Rectangle().fill(Color.black.opacity(0.01))` chin (`:198`) is an extra composited layer that exists only for hit-testing. Use `.contentShape` on an existing view instead.

### 2.8 Event monitoring

- **DragDetector** (`observers/DragDetector.swift:55-100`): global `leftMouseDragged` monitors receive **every drag event system-wide**. That is acceptable because the handler returns quickly when `!isDragging`, but:
  - Install the `leftMouseDragged` monitor **only after** `leftMouseDown` sees a pasteboard change, or install it lazily on mouse down and remove it on mouse up. That way the app receives no drag events during normal use.
  - Cache `validTypes` as a `static let`.
- **MediaKeyInterceptor** (`observers/MediaKeyInterceptor.swift:67-85`):
  - **Memory leak:** pass-through paths `return Unmanaged.passRetained(cgEvent)` (`:74, :106, :111, :121`). An event tap callback should return the event **unretained** (`passUnretained`). Each passed-through system-defined event currently leaks one retain.
  - The tap is on the **main run loop** with `.defaultTap` at `.headInsertEventTap`. When the main thread is busy rendering SwiftUI, **system-wide media and brightness keys are delayed**. Run the tap on a dedicated low-overhead thread, and hop to the main actor only for UI.
  - Handle `tapDisabledByTimeout` and `tapDisabledByUserInput` by re-enabling the tap.

### 2.9 Logging

There are 119 `print` and `NSLog` calls in the app target, including per-event logs such as battery events, `NSLog` on every play/pause change, and thumbnail generation. `NSLog` is synchronous and goes to the unified log. Replace these with `os.Logger` using `.debug` or `.info` (which cost almost nothing when not collected), or wrap them in `#if DEBUG`.

---

## 3. Open (expanded) mode

The rule for this mode: **spend resources only while open, keep frames smooth, and stop everything when the notch closes.** Opening happens on hover, so an animation that runs open-only still matters, but it is short-lived.

### 3.1 Timelines in the music player

`components/Notch/NotchHomeView.swift`

| Line | Issue | Fix |
|---|---|---|
| `:193` | `TimelineView(.animation(minimumInterval: musicManager.playbackRate > 0 ? 0.1 : nil))`: `playbackRate` is usually still `1` when **paused**, so it keeps ticking at 10 Hz | Use `.animation(minimumInterval: 0.5, paused: !musicManager.isPlaying)`. The time label changes once per second, and a ~200 pt slider over a 3-minute track moves about 1 pt/s. 2 Hz is plenty, and 1 Hz may also be fine |
| `:157` | Lyrics `TimelineView` at 4 Hz. Each tick rebuilds a `MarqueeText` (new `.id(text)`), scans unicode scalars, and calls `NSFont.preferredFont` | Tick only when synced lyrics exist and `isPlaying` is true. Compute the **next line's timestamp** and schedule just that (an `.explicit([nextLineDate])` timeline schedule), so ticks happen only when the line actually changes. Hoist the font |
| `:22` | `.drawingGroup().compositingGroup()` on `MusicControlsView` | `drawingGroup` rasterizes the controls with Metal on **every** change, including every timeline tick. Remove it. These are simple shapes and text |

### 3.2 Expensive blurs

`NotchHomeView.swift:41-56, 75-81, 465`, `BoringHeader.swift:27, 98`

- `albumArtBackground`: full-resolution `Image(nsImage:)` → `scaleEffect` → `rotationEffect` → **`blur(radius: 40)`**. It is still in the tree, at opacity 0, when paused.
- `albumArtDarkOverlay`: `blur(radius: 50)` on a rectangle.
- `mainContent.blur(radius: vm.notchState == .closed ? 30 : 0)` and header blurs animate a blur **over the whole content** during every open and close transition.

Large-radius blurs are among the most expensive GPU operations, and animating them is worse.

**Fixes:**
- **Pre-render the glow once per track:** downsample the artwork to about 64×64, blur it with `CIGaussianBlur` on a background queue, and show that small bitmap scaled up. That gives the same look for almost no GPU cost. Remove the view (`if isPlaying`) instead of animating its opacity to 0.
- Replace the dark-overlay blur with a plain `Color.black.opacity(0.8)` and a soft-edged `RoundedRectangle`, or a radial gradient.
- For open and close transitions, rely on `opacity` and `scale`, which are cheap, rather than animating `blur`.

### 3.3 Marquee text

`components/Live activities/MarqueeTextView.swift`

- It uses `.repeatForever` linear animation. While the notch is open with a long title, this drives frames at **display refresh rate (120 Hz on ProMotion)** for the whole time it is open. With title, artist and lyrics, 3 marquees can run at once.
- `GeometryReader` + `PreferenceKey` + `asyncAfter(0.01)` relayout on every text change.
- **Fixes:**
  - Stop the animation when the text fits (this already happens) **and** when the notch closes or the view is not visible.
  - Consider a low frame rate. A `TimelineView(.animation(minimumInterval: 1/30))` that computes the offset from time is enough for a marquee, or use a `CABasicAnimation` on a layer with `preferredFrameRateRange` set to 30 fps.
  - Run only one marquee at a time (for example, scroll the title, then the artist), which is also a common UX pattern.

### 3.4 Apple Music: artwork over Apple Events

`MediaControllers/AppleMusicController.swift`

Every `com.apple.Music.playerInfo` notification and every `forceUpdate()` (each hover-open) runs an AppleScript that returns `data of artwork 1 of current track`. That is often hundreds of KB to several MB serialized through Apple Events, and Music.app has to do work too.

**Fixes:**
- The `playerInfo` notification's `userInfo` already contains `Name`, `Artist`, `Album`, `Player State`, `Total Time`, `PersistentID` and more. **Parse the notification** for metadata, and run AppleScript only for the fields that are missing (position, shuffle, repeat, volume).
- Fetch artwork **only when `PersistentID` changes**.
- Cache compiled `NSAppleScript` objects (§3.5).

### 3.5 AppleScript execution

`helpers/AppleScriptHelper.swift`

- It compiles the script from source **on every call**. Compile each distinct script once with `compileAndReturnError`, and cache it.
- Each call runs in `Task.detached`. `NSAppleScript` is not thread-safe and should be used from one thread (historically, the main thread). Use a single serial executor or queue.
- For hot paths, consider `NSAppleEventDescriptor` and `ScriptingBridge`, or the MediaRemote path, instead of AppleScript.

### 3.6 Calendar

`components/Calendar/BoringCalendar.swift`

- `dateToString(for:)` (`:174-178`) creates a **`DateFormatter` per cell per render** (22 cells). Use a `static let` formatter, or `date.formatted(.dateTime.weekday(.abbreviated))`, which is cached internally.
- `dateForItemIndex` and `indexForDate` recompute `Calendar.current.startOfDay(Date())` per cell. Compute the start date once per render.
- `HStack` + `ForEach(0..<totalItems, id: \.self)` builds all items. That is fine at 22 items, but use `LazyHStack` if the range grows.
- `EventListView`: make sure `filteredEvents` is not recomputed in `body` (filter or sort per render). Cache it in `CalendarManager`.
- `CalendarManager` should refresh on `EKEventStoreChanged` (event-driven), not on view appearance. Check that it does not refetch on every open.

### 3.7 Shelf

- `ThumbnailService` (`components/Shelf/Services/ThumbnailService.swift:16`) uses an **unbounded `[String: NSImage]`**, and `clearCache()` is **never called** anywhere. Replace it with `NSCache` (`countLimit` about 50, plus a cost limit), and call `clearCache(for:)` when an item is removed from the shelf.
- `ShelfItemViewModel` (1112 lines). Make sure per-item work such as file attribute reads and app icon rendering (`nsAppIcon`, `:1075`) is cached, not repeated per render.
- `ShelfView` and `BoringHeader` use `@StateObject var tvm = ShelfStateViewModel.shared`. `@StateObject` with a shared singleton is a misuse (it should be `@ObservedObject`), though it is harmless for performance.

### 3.8 Webcam

`WebcamManager`/`CameraPreviewView`. Make sure the `AVCaptureSession` is **stopped on close**, not just hidden: `NotchHomeView.swift:459-460` only animates opacity and blur when closed. A running capture session keeps the camera on (and the green light), and is the single most expensive thing this app can do. Stop it in `vm.close()` and restart it on open if `isCameraExpanded`.

### 3.9 Open and close animation hygiene

- `ContentView.swift:123-128` applies `.animation(..., value: vm.notchState)` to the **whole** layout, plus `withAnimation(animationSpring)` in `doOpen()`. These are two competing animation sources for the same change. Pick one, preferably an explicit `withAnimation` at the call site, and remove the implicit `.animation` modifier.
- Content transition: `.scale(0.8).combined(with: .opacity).animation(.smooth(duration: 0.35))` together with blur. Drop the blur (§3.2).
- `matchedGeometryEffect` for `albumArt` and `spectrum` between the closed and open views is nice, but it needs both views to be in the hierarchy during the transition. Verify with the SwiftUI instrument that it does not trigger a full relayout every frame.
- Hover handling uses unstructured `Task`s with `await MainActor.run` inside a `@MainActor` view, which is redundant. Simplify them to `Task { @MainActor in ... }` or use `.task(id:)`.

---

## 4. Memory

Typical SwiftUI menu-bar apps settle around 30–60 MB physical footprint. The biggest variable costs here are images, caches and retained windows.

### 4.1 Downsample all artwork at decode time

Display sizes: closed about 20 pt, open 90 pt. At 2× that is at most **180 px**. Decode straight to that size with ImageIO, which avoids ever allocating the full-size bitmap:

```swift
func downsampledImage(from data: Data, maxPixel: Int = 256) -> NSImage? {
    let opts = [kCGImageSourceShouldCache: false] as CFDictionary
    guard let src = CGImageSourceCreateWithData(data as CFData, opts) else { return nil }
    let thumbOpts = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixel
    ] as CFDictionary
    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts) else { return nil }
    return NSImage(cgImage: cg, size: .zero)
}
```

Use this in `MusicManager.updateArtwork` (`:525-536`), which currently uses `NSImage(data:)` at full size. A 3000×3000 cover goes from about **36 MB to about 0.25 MB**.

- **`averageColor`** (`extensions/NSImage+Extensions.swift:19-106`) draws the full image into a **second full-size RGBA buffer** and loops over every pixel. Draw into a **16×16** context instead (CoreGraphics does the averaging during scaling), or use `CIAreaAverage` with a **shared, static `CIContext`**. `getBrightness()` creates a new `CIContext` per call, which is expensive. Make that context static.
- Drop `artworkData` once the image has been decoded (§2.6).

### 4.2 Caches

| Cache | Current | Recommendation |
|---|---|---|
| `ImageService` `URLCache` | **50 MB memory** / 100 MB disk (`ImageService.swift:22`) | 2–4 MB memory, 20–50 MB disk. Only a handful of covers are needed |
| `ThumbnailService` | Unbounded dictionary, never cleared | `NSCache` with limits, evicted on item removal |
| `URLSession.shared` for lyrics | Default shared cache | Fine. Or reuse `ImageService`'s session with a small cache |

Also respond to memory pressure: `DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical])` should flush the thumbnail and image caches.

### 4.3 Retained UI that is no longer visible

- **Settings window** (`SettingsWindowController.swift:62`). The `NSHostingView(SettingsView)`, an 1800-line view tree, is created once and kept forever by the singleton, even after the window closes. In `windowWillClose`, set `window.contentView = nil`, and recreate it in `showWindow()`. This alone can free several MB after the user visits Settings.
- **Onboarding window** (`boringNotchApp.swift:561-596`). `onboardingWindowController` is never released after onboarding finishes. Set it to `nil` in `onFinish`.
- When the notch is **closed**, the open-state views (`NotchHomeView`, `ShelfView`) are already removed (`if vm.notchState == .open`), which is good. Make sure managers they start, such as webcam and calendar fetches, are also stopped.

### 4.4 Binary and framework weight

- Linked packages: Lottie, Sparkle, Pow, swiftui-introspect, swift-collections, swift-syntax (macro host only; make sure it is not linked into the app), KeyboardShortcuts, Defaults, MacroVisionKit, SkyLightWindow, LaunchAtLogin, AsyncXPCConnection.
- Lottie (if replaced per §2.4) and Pow (check how much it is used) are the main candidates to remove. Frameworks cost dirty memory and launch time even if barely used.
- Release config already uses whole-module optimization and dead-code stripping. Also consider `SWIFT_OPTIMIZATION_LEVEL = -Osize` for Release and measure it. Size optimization often helps a background app's resident set more than speed optimization does.

---

## 5. Scheduling and energy

| Principle | Application in Boring Notch |
|---|---|
| **No polling while idle** | Already mostly true. Remaining: YouTube Music 2 s polling fallback (`YouTubeMusicController.swift:325`). Back off to 5–10 s when paused, and stop polling when the app is not running (watch `NSWorkspace.didLaunch/TerminateApplication`) |
| **Timer tolerance** | Any remaining `Timer` should set `timer.tolerance = interval * 0.1` or more, so the system can coalesce wakeups |
| **QoS** | Artwork decode and average color run at `.userInitiated`. These are background tasks, so use `.utility`. Lyrics: `.utility` |
| **Pause when invisible** | Observe `NSWorkspace.screensDidSleepNotification` / `screensDidWakeNotification`, `com.apple.screenIsLocked` (already observed), and `NSWindow.didChangeOcclusionStateNotification`. On sleep or occlusion: pause the visualizer, Lottie and marquees, and skip artwork and lyrics work until wake |
| **Low Power Mode** | Observe `NSProcessInfoPowerStateDidChange` (already used by the battery manager). Use a static visualizer, no face blinking, and no shadows |
| **Debounce media updates** | Some players emit bursts on track change (title, then artwork, then duration). Coalesce controller updates in a short window (about 50–100 ms) before publishing, so the UI renders once per change |
| **Structured concurrency** | Replace `DispatchWorkItem` and `asyncAfter` chains (`MusicManager.triggerFlipAnimation`, `BatteryActivityManager.processNextNotification`, `BoringExtrasMenu`) with cancellable `Task`s tied to the owner's lifetime |
| **Battery notification queue** | `BatteryActivityManager.processNextNotification` adds a **1 s delay per event, serially**. On plug-in, 3–4 events produce 3–4 s of staggered UI updates and HUD toggles. Coalesce them into a single update |

---

## 6. Profiling plan

Measure before and after each fix. Always profile a **Release** build (`-Onone` in Debug distorts everything).

### 6.1 Quick checks (no tooling)

- **Activity Monitor** → CPU tab → add the *Idle Wake Ups* column, plus the Energy and Memory tabs. Record in each scenario:
  - A. Closed, nothing playing, face off
  - B. Closed, face on
  - C. Closed, music playing (spectrum)
  - D. Closed, music playing (Lottie)
  - E. Open, music playing, lyrics on
  - F. Open → closed, after 60 s (check that everything stopped)
  - G. After 8 h of normal use. **This is the leak check.** The face-timer leak shows up as wakeups rising over time.
- Terminal checks:
  ```sh
  top -pid $(pgrep -x boringNotch) -stats pid,cpu,idlew,mem,power
  footprint boringNotch              # physical footprint breakdown
  vmmap --summary boringNotch        # image/IOSurface/malloc regions
  heap boringNotch | head -40        # largest object classes (look for NSImage/CGImage/NSBitmapImageRep)
  ```
- SwiftUI: temporarily add `let _ = Self._printChanges()` in `ContentView.body` and the music views to see **why** each re-render happens.

### 6.2 Instruments via `xctrace`

Available templates on this machine include *Time Profiler*, *SwiftUI*, *Animation Hitches*, *Allocations*, *Leaks*, *Power Profiler*, *Activity Monitor*, *System Trace*, *Swift Concurrency*.

```sh
# Attach to the running app (Release build) for 60s in each scenario
xcrun xctrace record --template 'Time Profiler'    --attach boringNotch --time-limit 60s --output closed-idle.trace
xcrun xctrace record --template 'SwiftUI'          --attach boringNotch --time-limit 30s --output open-swiftui.trace
xcrun xctrace record --template 'Animation Hitches' --attach boringNotch --time-limit 30s --output open-hitches.trace
xcrun xctrace record --template 'Allocations'      --attach boringNotch --time-limit 120s --output alloc.trace
xcrun xctrace record --template 'Leaks'            --attach boringNotch --time-limit 120s --output leaks.trace
xcrun xctrace record --template 'Power Profiler'   --attach boringNotch --time-limit 300s --output power.trace

# Explore results
xcrun xctrace toc --input open-swiftui.trace
xcrun xctrace list tracks --input closed-idle.trace --type "Process/Thread" | grep boringNotch
```

What to look for:

| Template | Mode | Signal |
|---|---|---|
| Time Profiler | Closed | Any app main-thread samples while idle. Expect `CFRunLoopTimer` hits from the face and spectrum timers, and `NowPlayingController` JSON parsing on track change |
| SwiftUI | Both | *All Updates* summary: count of `ContentView` body updates per second while closed (target: about 0 between track changes). *Downstream Updates*: shows the fan-out from `MusicManager` |
| Animation Hitches | Open | Hitches during open and close (blur), and while scrolling the calendar or shelf |
| Allocations | Both | `CGImage`, `NSBitmapImageRep` and `IOSurface` sizes after track changes (full-resolution artwork). Growth across open and close cycles. *Mark Generation* before and after 20 open/close cycles |
| Leaks | Both | `CFRunLoopTimer` (face), `CGEvent` (event tap `passRetained`) |
| Power Profiler | Closed | CPU and GPU energy impact over 5 minutes with music playing. The primary metric for "is it invisible to the battery" |
| Swift Concurrency | Both | Accumulating unstructured `Task`s (hover tasks, `forceUpdate`, lyrics) |

### 6.3 Signposts for repeatable measurements

Add `OSSignposter` intervals around: `updateFromPlaybackState`, artwork decode, average color, lyrics fetch, `open()` → first frame, and `close()`. Then `xctrace show --track "os_signpost/<your subsystem>" --summary "Summary: Intervals"` gives counts and durations to compare before and after each change.

### 6.4 Suggested budgets (to confirm after baseline)

| Metric | Closed, paused | Closed, playing | Open |
|---|---|---|---|
| App CPU (avg) | ≈ 0% | < 0.5% | < 10% while animating |
| Idle wakeups/s | < 1 | < 2 | n/a |
| Physical footprint | < 40 MB | < 45 MB | < 70 MB, returning to closed level within 30 s |
| SwiftUI `ContentView` updates/s | 0 | ~0 (only on track or state change) | n/a |
| Hitches | n/a | n/a | 0 during open and close |

---

## 7. Implementation roadmap

**Phase 1: quick wins (about a day, low risk)**
1. Fix the face timer leak (§2.1).
2. Guard `timestampDate` and other unconditional publishes (§2.2).
3. Remove unused `@ObservedObject`s from `ContentView` (§2.3).
4. Downsample artwork, and run `averageColor` on a thumbnail (§4.1).
5. Static `ISO8601DateFormatter`, `JSONDecoder`, `DateFormatter` and `NSRegularExpression` (§2.6, §3.6, §2.5).
6. Slider `TimelineView` paused when not playing, and 1–2 Hz (§3.1).
7. Remove `.drawingGroup()` from music controls (§3.1).
8. Event tap `passRetained` → `passUnretained` (§2.8).
9. Bundle the Lottie JSON (§2.4).
10. Shrink `URLCache`, `NSCache` for thumbnails, release the settings and onboarding windows (§4.2, §4.3).

**Phase 2: structural (several days)**
1. Migrate `MusicManager`, `BoringViewCoordinator`, `BoringViewModel` and `BatteryStatusViewModel` to `@Observable`.
2. Split `ContentView` into small `View` structs. Move `Defaults[]` reads to `@Default`.
3. Visualizer as a pure Core Animation keyframe loop, paused on occlusion, sleep or lock.
4. Lazy lyrics. Throttle `forceUpdate`. Apple Music parses notification `userInfo` and fetches artwork only on `PersistentID` change.
5. Replace large blurs with a pre-blurred thumbnail glow. Remove blur from transitions.
6. NowPlaying `Data`-based line parser. Single artwork copy.
7. Pause-when-invisible infrastructure (screen sleep, lock, occlusion, Low Power Mode).

**Phase 3: investigate (measure first)**
1. Resize the window when closed instead of keeping it at a fixed 640×210.
2. Replace or remove Lottie and Pow.
3. Move the media-key event tap off the main thread.
4. Replace the perl `mediaremote-adapter` process with a lighter native helper, if feasible.
5. `-Osize` for Release.

---

## Appendix: file index of findings

| File | Lines | Finding |
|---|---|---|
| `components/AnimatedFace.swift` | 43-59 | Timer leak per appearance |
| `managers/MusicManager.swift` | 187, 236, 291, 469, 509-523, 525-536, 556-583 | Unconditional publish, eager lyrics, regex per line, flip work items, full-resolution decode, animated global publishes |
| `ContentView.swift` | 18-25, 46-81, 111-129, 207-213, 246-487 | Over-observation, `Defaults[]` in body, always-on shadow and compositing, `@ViewBuilder` functions instead of views |
| `components/Music/MusicVisualizer.swift` | 57-87 | App-side 0.3 s timer |
| `components/Music/LottieAnimationView.swift` | 15 | Remote JSON |
| `components/LottieView.swift` | 33-50 | Plays regardless of state; main-thread engine |
| `components/Notch/NotchHomeView.swift` | 22, 41-81, 157, 193, 459-465 | `drawingGroup`, blurs, timelines, camera not stopped |
| `components/Live activities/MarqueeTextView.swift` | 52-92 | `repeatForever` at display refresh rate |
| `MediaControllers/NowPlayingController.swift` | 58, 269-284, 374-404 | Formatter and decoder per line, O(n²) buffer, artwork copies |
| `MediaControllers/AppleMusicController.swift` | 43-52, 131-199 | Full AppleScript, including artwork, per notification |
| `helpers/AppleScriptHelper.swift` | 11-25 | Compile per call, detached threads |
| `extensions/NSImage+Extensions.swift` | 19-136 | Full-resolution average color, `CIContext` per call |
| `components/Calendar/BoringCalendar.swift` | 140-178 | `DateFormatter` per cell |
| `components/Shelf/Services/ThumbnailService.swift` | 16, 46-52 | Unbounded cache, never cleared |
| `managers/ImageService.swift` | 22 | 50 MB memory cache |
| `observers/MediaKeyInterceptor.swift` | 67-85, 74/106/111/121 | Main-run-loop tap, retained-event leak |
| `observers/DragDetector.swift` | 64 | Always-on global drag monitor |
| `components/Settings/SettingsWindowController.swift` | 62 | Hosting view retained forever |
| `managers/BatteryActivityManager.swift` | 175-190 | 1 s serial delay per event |
| `MediaControllers/YouTube Music Controller/YouTubeMusicController.swift` | 325 | 2 s polling fallback |

---

## Appendix B: Feature baseline: widgets and the hardware monitor (2026-11-29)

Measured on an M5 Pro, Debug build, with the `[Perf]` monitor and `/tmp/bn-bench` hooks. Debug-only
perf logging is included in these numbers (about 0.05% while the notch is open).

| Scenario | CPU | Wakeups | Memory |
|---|---|---|---|
| Closed, idle (no stats) | 0.016% | ~0.3/s | ~36–43 MB |
| Closed with opt-in hardware stats (5 s interval) | 0.05% (+0.034%) | 0.3–0.6/s | no change |
| Open on Home, steady | 0.20% | ~3/s | +3 MB while open |
| Open on Hardware widget, steady (2 s interval) | 0.43% (~7.6 ms per update) | ~2–3/s | no measurable change |

Per-sample read costs: CPU and memory ~0, network ~0.35 ms, power (battery telemetry `SystemLoad`)
~0.15 ms. Temperature runs in the XPC helper on a rotating subset of 3 of the 42 die sensors, plus
the battery every third read: ~2–3 ms every 5 s, compared with 79 ms to read all 76 sensors.

Design rules that keep it cheap:
- **Sampling only runs while it's on screen.** Clients are reference counted (open widget, or the
  closed-notch stats), and there is no timer when neither is attached.
- **Memory stays fixed.** History is fixed 60-sample ring buffers (~1.5 KB), and no charting
  framework is used. Sparklines are one `Path` each.
- **Tiles have fixed sizes**, computed from the known content width. Flexible frames plus
  `minimumScaleFactor` had cost about 3.6 ms of layout per update.
- **The swipe monitor only exists while the notch is open.** It changes one page per gesture with a
  transform-only transition, with no interactive tracking.

---

## Appendix C: Windhawk-parity features (2026-11-29)

Same setup as Appendix B (M5 Pro, Debug build). "All opt-in features on" means privacy indicators,
idle clock, closed-notch lyrics, weather widget, Bluetooth batteries and quick lookup all enabled.

| Scenario | CPU | Memory |
|---|---|---|
| Closed, idle, all opt-in features on (60 s) | 0.033% (same as the baseline) | 35.1 MB |
| Weather fetch (Open-Meteo) | 90 ms, ~800 bytes, at most every 30 min while shown | cache ~200 bytes |
| Lyrics web fetch (first play) | 390 ms, then served from the disk cache | cache capped at 25 MB by default |
| Quick lookup panel | — | +1.5 MB while open; released on close (~0.9 MB one-time text-system setup stays) |

How each feature stays cheap:
- **Privacy dots:** CoreMediaIO and CoreAudio "running somewhere" listeners, registered only while
  the setting is on. No polling. The dots are static, not pulsing, so no animation runs during calls.
- **Idle clock:** a `.periodic` timeline aligned to the start of the minute, so it ticks once a
  minute. "Show seconds" ticks every second and costs a little more energy.
- **Closed-notch lyrics:** reuses `LyricsSchedule`, which only ticks when a new line begins.
  Enabling it means lyrics are fetched on track change instead of waiting for the notch to open.
- **Weather:** fetched only when the widget appears and the data is older than 30 minutes. No
  timers. The "updated" time is static text, not a live relative time.
- **Bluetooth batteries:** read through the XPC helper only when the open notch appears, at most
  once a minute.
- **Quick lookup:** the panel and its SwiftUI tree are created on the hotkey and destroyed on close.
  The global hotkey is only registered while the feature is enabled. Definitions are offline;
  Wikipedia is only queried on request.
- **Themes:** solid colours cost nothing. The translucent option uses a live material blur, which
  costs GPU whenever content behind the notch changes, so it is opt-in and off by default.
