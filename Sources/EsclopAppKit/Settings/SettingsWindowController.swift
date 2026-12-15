// SPDX-License-Identifier: GPL-3.0-or-later
//
// The Settings window, an AppKit window around `SettingsView`, so the menu, `esclop://settings`
// links and other windows can open it at a pane and row. One window, reused.

import AppKit
import EsclopCore
import SwiftUI

@MainActor
public final class SettingsWindowController {
    public let model: SettingsViewModel
    public let agents: AgentsModel
    let actions: SettingsActions
    private(set) var window: NSWindow?
    private var closeObserver: NSObjectProtocol?

    public init(model: SettingsViewModel, agents: AgentsModel = AgentsModel(), actions: SettingsActions) {
        self.model = model
        self.agents = agents
        self.actions = actions
    }

    public var isVisible: Bool { window?.isVisible ?? false }

    public func show(_ route: SettingsRoute? = nil) {
        if let route { model.open(route) }
        if model.pane == .agents { Task { await agents.refresh() } }
        let window = window ?? makeWindow()
        self.window = window
        // The pane's name from the first moment: opened by a link at launch, the window said
        // "Settings" until SwiftUI's title bridging caught up.
        window.title = model.pane.title
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// Opens the window for an `esclop://settings` link. False when the link is not one.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard let route = SettingsRoute(url: url, paneOf: model.pane(of:)) else { return false }
        show(route)
        return true
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingController(rootView: SettingsView(model: model, agents: agents, actions: actions))
        host.sceneBridgingOptions = [.title]
        let window = NSWindow(contentViewController: host)
        window.title = model.pane.title
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        // The pane's heading names it; the title stays for the Window menu and VoiceOver.
        window.titleVisibility = .hidden
        window.dressWarm()
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 780, height: 600))
        window.contentMinSize = NSSize(width: 720, height: 480)
        window.center()
        window.setFrameAutosaveName("dev.esclop.settings")
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak model] _ in
            MainActor.assumeIsolated {
                if model?.editor?.settingsOrigin != nil { model?.editor?.discardTry() }
            }
        }
        return window
    }
}
