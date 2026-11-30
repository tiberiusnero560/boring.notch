//
//  QuickLookupPanel.swift
//  boringNotch
//
//  Hotkey-triggered word/phrase lookup under the notch.
//

import AppKit
import CoreServices
import Defaults
import SwiftUI

/// A small key-capable panel under the notch (the notch window itself can't take keyboard focus).
/// Created when the hotkey is pressed and released when dismissed, so it costs nothing while
/// unused. Definitions come from the built-in macOS dictionary (offline); a Wikipedia summary is
/// fetched only on request.
@MainActor
final class QuickLookupController {
    static let shared = QuickLookupController()

    private var panel: LookupPanel?
    /// Recent queries, in memory only (never written to disk)
    fileprivate var recent: [String] = []

    private init() {}

    func toggle() {
        if panel != nil { close() } else { show() }
    }

    func show() {
        guard Defaults[.enableQuickLookup], panel == nil else { return }
        let size = NSSize(width: 460, height: 260)
        let screen = NSScreen.screen(withUUID: BoringViewCoordinator.shared.selectedScreenUUID) ?? NSScreen.main
        guard let screen else { return }
        let menuBarHeight = screen.frame.maxY - screen.visibleFrame.maxY
        let origin = NSPoint(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.maxY - menuBarHeight - size.height - 8)

        let panel = LookupPanel(contentRect: NSRect(origin: origin, size: size))
        panel.contentView = NSHostingView(rootView: QuickLookupView(onClose: { [weak self] in self?.close() }))
        panel.onResignKey = { [weak self] in self?.close() }
        panel.makeKeyAndOrderFront(nil)
        self.panel = panel
        PerfLog.event("Quick lookup: opened")
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        panel.onResignKey = nil
        panel.orderOut(nil)
        // Release the SwiftUI tree so the panel costs no memory while closed
        panel.contentView = nil
        PerfLog.event("Quick lookup: closed")
    }

    fileprivate func remember(_ query: String) {
        recent.removeAll { $0.caseInsensitiveCompare(query) == .orderedSame }
        recent.insert(query, at: 0)
        if recent.count > 5 { recent.removeLast() }
    }
}

/// Borderless panel that can become key (to receive typing) without activating the app.
private final class LookupPanel: NSPanel {
    var onResignKey: (() -> Void)?

    init(contentRect: NSRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .mainMenu + 4
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        appearance = NSAppearance(named: .darkAqua)
    }

    override var canBecomeKey: Bool { true }

    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }

    override func cancelOperation(_ sender: Any?) {
        onResignKey?()
    }
}

private struct QuickLookupView: View {
    let onClose: () -> Void

    @State private var query = ""
    @State private var result: LookupResult?
    @State private var isLoadingWikipedia = false
    @FocusState private var focused: Bool

    struct LookupResult: Equatable {
        let term: String
        let text: String
        let source: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.gray)
                TextField("Look up a word or phrase", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .focused($focused)
                    .onSubmit { lookUp(query) }
                if !query.isEmpty {
                    Button { query = ""; result = nil } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.gray)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))

            if let result {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(result.term).font(.headline).foregroundStyle(.white)
                        Text(result.text)
                            .font(.system(size: 13))
                            .foregroundStyle(.white.opacity(0.85))
                            .textSelection(.enabled)
                        Text(result.source).font(.caption2).foregroundStyle(.gray)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if result.source != "Wikipedia" {
                    Button(isLoadingWikipedia ? "Loading…" : "Search Wikipedia") { lookUpWikipedia(result.term) }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(Color.effectiveAccent)
                        .disabled(isLoadingWikipedia)
                }
            } else if !QuickLookupController.shared.recent.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recent").font(.caption2).foregroundStyle(.gray)
                    ForEach(QuickLookupController.shared.recent, id: \.self) { term in
                        Button(term) { query = term; lookUp(term) }
                            .buttonStyle(.plain)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                Spacer(minLength: 0)
            } else {
                Text("Press Return to look up. Definitions come from the macOS dictionary, offline. Press Esc to close.")
                    .font(.caption)
                    .foregroundStyle(.gray)
                Spacer(minLength: 0)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 16).fill(Color.black))
        .onAppear { focused = true }
    }

    private func lookUp(_ term: String) {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        QuickLookupController.shared.remember(trimmed)
        let range = CFRange(location: 0, length: (trimmed as NSString).length)
        if let definition = DCSCopyTextDefinition(nil, trimmed as CFString, range)?.takeRetainedValue() as String? {
            result = LookupResult(term: trimmed, text: definition, source: "Dictionary")
        } else {
            result = LookupResult(term: trimmed, text: "No dictionary entry found.", source: "Dictionary")
        }
    }

    private func lookUpWikipedia(_ term: String) {
        guard let encoded = term.replacingOccurrences(of: " ", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://en.wikipedia.org/api/rest_v1/page/summary/\(encoded)") else { return }
        isLoadingWikipedia = true
        Task {
            defer { isLoadingWikipedia = false }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let extract = json["extract"] as? String, !extract.isEmpty
            else {
                result = LookupResult(term: term, text: "No Wikipedia article found.", source: "Wikipedia")
                return
            }
            result = LookupResult(term: (json["title"] as? String) ?? term, text: extract, source: "Wikipedia")
        }
    }
}
