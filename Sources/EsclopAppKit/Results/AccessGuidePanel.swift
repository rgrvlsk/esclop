// SPDX-License-Identifier: GPL-3.0-or-later
//
// The guide under System Settings while Files & Folders is open from a failed card's Grant
// Access…: which row to open and which switch to turn on (`ReadAccess`). It follows the window,
// and goes when the window closes, when the person closes it, or once the file can be read, which
// it checks every second; L'Esclop then tries again. Placement is Kiln's helper (kiln 8571e2b):
// the largest normal-layer System Settings window, found by bundle id; centred under its content
// pane; inside its bottom edge when the Dock leaves no room below.

import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class AccessGuidePanel {
    static let shared = AccessGuidePanel()
    static let size = NSSize(width: 440, height: 124)

    private var panel: NSPanel?
    private var timer: Timer?
    private var sawSettings = false
    private var shownAt = Date()
    private var checkedAt = Date.distantPast
    /// System Settings' window as last looked up, and the timer ticks since `show`.
    private var settingsFrame: NSRect?
    private var ticks = 0
    /// Where the window list is read: it waits on the window server, 5 to 10 ms a time with 60
    /// windows on screen, which the main thread would spend 60 times a second.
    private let lookups = DispatchQueue(label: "dev.esclop.access-guide")
    private var lookingUp = false
    private var granted: () -> Bool = { false }
    private var onGranted: () -> Void = {}

    /// Shows the guide for `access` until `granted` holds, then calls `onGranted` once.
    func show(_ access: ReadAccess, granted: @escaping () -> Bool, onGranted: @escaping () -> Void) {
        close()
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let host = FirstMouseHostingView(rootView: AccessGuideView(access: access, row: Bundle.main.bundleURL.lastPathComponent) {
            AccessGuidePanel.shared.close()
        })
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: Self.size)
        panel.contentView = host
        self.panel = panel
        self.granted = granted
        self.onGranted = onGranted
        sawSettings = false
        shownAt = Date()
        checkedAt = Date()
        ticks = 0
        settingsFrame = nil
        lookUp()
        // Invisible until it docks, so it never shows away from System Settings.
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        dock()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { _ in
            MainActor.assumeIsolated { AccessGuidePanel.shared.tick() }
        }
    }

    func close() {
        timer?.invalidate()
        timer = nil
        panel?.close()
        panel = nil
    }

    private func tick() {
        // Look System Settings up 10 times a second and glide toward it at 60.
        ticks += 1
        if ticks % 6 == 0 { lookUp() }
        dock()
        guard panel != nil, Date().timeIntervalSince(checkedAt) >= 1 else { return }
        checkedAt = Date()
        guard granted() else { return }
        let done = onGranted
        close()
        done()
    }

    private func dock() {
        guard let panel else { return }
        guard let frame = settingsFrame else {
            // Closed after it appeared, or never opened: nothing to dock to.
            if sawSettings || Date().timeIntervalSince(shownAt) > 15 { close() }
            return
        }
        // ponytail: the sidebar width is Kiln's estimate; measure System Settings' split view if
        // the guide is seen off-centre under the list.
        let sidebar: CGFloat = 260
        let paneMidX = frame.minX + sidebar + (frame.width - sidebar) / 2
        var origin = NSPoint(x: paneMidX - Self.size.width / 2, y: frame.minY - Self.size.height - 10)
        if let visible = (NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main)?.visibleFrame {
            if origin.y < visible.minY + 8 { origin.y = frame.minY + 52 }
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - Self.size.width - 8)
        }
        guard sawSettings else {
            sawSettings = true
            panel.setFrameOrigin(origin)
            NSAnimationContext.runAnimationGroup { $0.duration = 0.2; panel.animator().alphaValue = 1 }
            return
        }
        // Ease toward the target each frame, so following the window glides.
        let current = panel.frame.origin
        let dx = origin.x - current.x, dy = origin.y - current.y
        guard abs(dx) > 0.5 || abs(dy) > 0.5 else {
            if current != origin { panel.setFrameOrigin(origin) }
            return
        }
        panel.setFrameOrigin(NSPoint(x: current.x + dx * 0.25, y: current.y + dy * 0.25))
    }

    /// Reads System Settings' window on `lookups` and keeps it as `settingsFrame`, one read at a time.
    private func lookUp() {
        guard !lookingUp else { return }
        lookingUp = true
        lookups.async {
            let window = Self.systemSettingsWindow()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let guide = AccessGuidePanel.shared
                    guide.lookingUp = false
                    let mainHeight = NSScreen.screens.first?.frame.height ?? 0
                    guide.settingsFrame = window.map { NSRect(x: $0.minX, y: mainHeight - $0.maxY, width: $0.width, height: $0.height) }
                }
            }
        }
    }

    /// The largest normal-layer System Settings window, in the window server's coordinates (top
    /// left). Window bounds and owners need no Screen Recording permission; only titles and
    /// contents would.
    nonisolated private static func systemSettingsWindow() -> CGRect? {
        // One lookup for System Settings, not one per window (each costs about 0.1 ms).
        let settings = Set(NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").map(\.processIdentifier))
        guard !settings.isEmpty,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        let frames = windows.compactMap { window -> CGRect? in
            guard window[kCGWindowLayer as String] as? Int == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  settings.contains(pid),
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  rect.width > 200, rect.height > 200
            else { return nil }
            return rect
        }
        return frames.max(by: { $0.width * $0.height < $1.width * $1.height })
    }
}

/// The panel never becomes key, so its close button acts on the first click.
private final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct AccessGuideView: View {
    let access: ReadAccess
    /// L'Esclop's row in the list, named as System Settings names it ("L'Esclop.app").
    let row: String
    let close: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var nudge = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Ink.warm)
                    .offset(y: nudge ? -3 : 1)
                    .accessibilityHidden(true)
                Text(Strings.text("Let L’Esclop read the file"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Ink.text)
            }
            // Each row as System Settings shows it: the icon, then the name.
            step(1, Strings.text("In the list above, open"), icon: NSImage(named: NSImage.applicationIconName) ?? NSImage(), name: row)
            step(2, Strings.text("Turn on"), icon: Self.icon(for: access), name: access.switchName)
            Text(Strings.text("L’Esclop then tries again by itself."))
                .font(.system(size: 11))
                .foregroundStyle(Ink.secondary)
        }
        .padding(.leading, 18)
        .padding(.trailing, 30)
        .padding(.vertical, 16)
        .frame(width: AccessGuidePanel.size.width, height: AccessGuidePanel.size.height, alignment: .topLeading)
        .glassSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.secondary)
            }
            .buttonStyle(.plain)
            .help(Strings.text("Close"))
            .accessibilityLabel(Strings.text("Close"))
            .padding(8)
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { nudge = true }
        }
    }

    private func step(_ number: Int, _ text: String, icon: NSImage, name: String) -> some View {
        HStack(spacing: 6) {
            Text("\(number).")
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(Ink.secondary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Ink.text)
            // Drawn at its size: a whole icon family (up to 1024 px) can wash out the rendering.
            Image(nsImage: NSImage(size: NSSize(width: 20, height: 20), flipped: false) { icon.draw(in: $0); return true })
                .accessibilityHidden(true)
            Text(name)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Ink.text)
                .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(number). \(text) \(name)")
    }

    /// The icon System Settings shows beside the switch: the app's, the folder's, a drive's.
    static func icon(for access: ReadAccess) -> NSImage {
        let workspace = NSWorkspace.shared
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch access {
        case .desktop: return workspace.icon(forFile: home.appendingPathComponent("Desktop").path)
        case .documents: return workspace.icon(forFile: home.appendingPathComponent("Documents").path)
        case .downloads: return workspace.icon(forFile: home.appendingPathComponent("Downloads").path)
        case .removableVolumes: return NSImage(systemSymbolName: "externaldrive", accessibilityDescription: nil) ?? NSImage()
        case .networkVolumes: return NSImage(systemSymbolName: "network", accessibilityDescription: nil) ?? NSImage()
        case let .appData(_, bundleID):
            return workspace.urlForApplication(withBundleIdentifier: bundleID).map { workspace.icon(forFile: $0.path) }
                ?? workspace.icon(for: .application)
        }
    }
}

extension AppModel {
    /// Opens Files & Folders with the guide. Once the card's file can be read, every failed card
    /// waiting on the same switch tries again. If System Settings asks to quit L'Esclop for the
    /// switch to count, the cards go with it (they live in memory): the person copies or drops
    /// the file again.
    func grantAccess(for card: ResultCard) {
        guard let access = card.readAccess else { return }
        let source = card.source
        FolderRow.openPrivacySettings()
        AccessGuidePanel.shared.show(access, granted: { FileManager.default.isReadableFile(atPath: source.path) }) { [weak self] in
            guard let self else { return }
            let waiting = cards.filter { $0.readAccess == access && $0.failure == .optimise }
            waiting.forEach { self.perform(.retry, on: $0) }
        }
        // The guide never takes focus, so VoiceOver hears its steps here.
        Self.postAnnouncement([
            Strings.text("Let L’Esclop read the file"),
            "\(Strings.text("In the list above, open")) \(Bundle.main.bundleURL.lastPathComponent)",
            "\(Strings.text("Turn on")) \(access.switchName)",
        ].joined(separator: ". "))
    }
}
