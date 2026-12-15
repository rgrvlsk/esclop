// SPDX-License-Identifier: GPL-3.0-or-later

// The app groups settings by the work they affect. The registry stays stable for the CLI and MCP.

import EsclopCore
import Foundation

public enum SettingsPane: String, CaseIterable, Identifiable, Hashable, Sendable {
    case clipboard, folders, dragDrop, workflows, compression, saving, results, shortcuts, uploads, agents, general

    public var id: String { rawValue }
    public var title: String { Strings.text(englishTitle) }

    public var englishTitle: String {
        switch self {
        case .clipboard: "Clipboard"
        case .folders: "Folders"
        case .dragDrop: "Drag & Drop"
        case .workflows: "Workflows"
        case .compression: "Compression"
        case .saving: "Saving"
        case .results: "Results"
        case .shortcuts: "Shortcuts"
        case .uploads: "Uploads"
        case .agents: "Agents"
        case .general: "General"
        }
    }

    public var symbol: String {
        switch self {
        case .clipboard: "clipboard"
        case .folders: "folder"
        case .dragDrop: "tray.and.arrow.down"
        case .workflows: "point.3.connected.trianglepath.dotted"
        case .compression: "square.stack.3d.down.right"
        case .saving: "externaldrive"
        case .results: "rectangle.stack"
        case .shortcuts: "keyboard"
        case .uploads: "icloud.and.arrow.up"
        case .agents: "sparkles"
        case .general: "gearshape"
        }
    }

    public var panels: [SettingsPanel] {
        typealias S = EsclopSettings
        switch self {
        case .clipboard:
            return [
                SettingsPanel("automatic.clipboard", Strings.text("When copying"), keys: [
                    S.enableClipboardOptimiser.key, S.optimiseVideoClipboard.key, S.optimisePDFClipboard.key, S.optimiseAudioClipboard.key,
                    S.optimiseURLClipboard.key, S.optimiseImagePathClipboard.key,
                ]),
                SettingsPanel("clipboard.results", Strings.text("When finished"), keys: [S.autoCopyToClipboard.key, S.appendClipboardResults.key]),
                SettingsPanel("clipboard.exceptions", Strings.text("Exceptions"), keys: [S.clipboardIgnoredAppBundleIds.key, S.clipboardRules.key]),
            ]
        case .folders:
            return [
                SettingsPanel("folders.pause", nil, keys: [S.pauseAutomaticOptimisations.key]),
                SettingsPanel("folders.list", Strings.text("New files"), keys: [S.imageDirs.key, S.videoDirs.key, S.pdfDirs.key, S.audioDirs.key, S.watchedFolderRules.key]),
                SettingsPanel("folders.types", Strings.text("Active types in folders"), symbol: "checklist", collapsible: true,
                              keys: [S.enableAutomaticImageOptimisations.key, S.enableAutomaticVideoOptimisations.key,
                                     S.enableAutomaticPDFOptimisations.key, S.enableAutomaticAudioOptimisations.key]),
                SettingsPanel("folders.limits", Strings.text("File size and count"), symbol: "gauge.with.dots.needle.50percent", collapsible: true, keys: [
                    S.minImageSizeKB.key, S.maxImageSizeMB.key, S.maxImageFileCount.key,
                    S.minVideoSizeKB.key, S.maxVideoSizeMB.key, S.maxVideoFileCount.key,
                    S.maxPDFSizeMB.key, S.maxPDFFileCount.key, S.maxAudioSizeMB.key, S.maxAudioFileCount.key,
                ]),
            ]
        case .dragDrop:
            return [
                SettingsPanel("results.dropZone", Strings.text("Drop zone"), symbol: "tray.and.arrow.down", switchKey: S.enableDragAndDrop.key,
                              keys: [S.dropZoneOnlyWithOption.key, S.copyDroppedResults.key]),
                SettingsPanel("drop.zones", nil, keys: [S.presetZones.key]),
            ]
        case .workflows:
            return [] // Stored as .pipeline files, never as defaults.
        case .compression:
            return [
                SettingsPanel("compression.images", Strings.text("Quality"), kind: .image, keys: [
                    S.imageCompression.key, S.imageAggressiveCompression.key, S.useAggressiveOptimisationJPEG.key,
                    S.useAggressiveOptimisationPNG.key, S.useAggressiveOptimisationGIF.key,
                ]),
                SettingsPanel("image.format", Strings.text("Format"), kind: .image, keys: [S.formatsToConvertToJPEG.key, S.formatsToConvertToPNG.key, S.adaptiveImageSize.key]),
                SettingsPanel("image.size", Strings.text("Dimensions"), kind: .image, keys: [S.downscaleRetinaImages.key, S.downscaleFactor.key, S.cropSizes.key]),
                SettingsPanel("compression.video", Strings.text("Quality"), kind: .video, keys: [
                    S.videoCompression.key, S.videoAggressiveCompression.key, S.useAggressiveOptimisationMP4.key,
                ]),
                SettingsPanel("video.format", Strings.text("Format"), kind: .video, keys: [S.formatsToConvertToMP4.key, S.videoEncoder.key]),
                SettingsPanel("video.speed", Strings.text("Playback"), kind: .video, keys: [S.capVideoFPS.key, S.targetVideoFPS.key, S.minVideoFPS.key, S.playbackSpeedFrames.key]),
                SettingsPanel("video.audio", Strings.text("Sound"), kind: .video, keys: [S.removeAudioFromVideos.key, S.convertAudioToAAC.key]),
                SettingsPanel("video.gif", "GIF", kind: .video, keys: [S.gifMaxWidth.key, S.gifFPS.key]),
                SettingsPanel("compression.pdf", Strings.text("Quality"), kind: .pdf, keys: [S.pdfDPI.key, S.useAggressiveOptimisationPDF.key]),
                SettingsPanel("compression.audio", Strings.text("Quality"), kind: .audio, keys: [S.audioCompression.key, S.audioAggressiveCompression.key]),
                SettingsPanel("audio.format", Strings.text("Format"), kind: .audio, keys: [S.formatsToConvertToAAC.key, S.formatsToConvertToMP3.key]),
                SettingsPanel("audio.sound", Strings.text("Sound and artwork"), kind: .audio, keys: [S.normalizeLoudness.key, S.loudnessTarget.key, S.audioCoverArt.key]),
                SettingsPanel("compression.shared", Strings.text("Shared settings"), keys: [S.stripMetadata.key, S.preserveDates.key, S.keepHDR.key]),
            ]
        case .saving:
            return [
                SettingsPanel("saving.image", Strings.text("Destination"), kind: .image, keys: [S.optimisedImageBehaviour.key, S.convertedImageBehaviour.key]),
                SettingsPanel("saving.video", Strings.text("Destination"), kind: .video, keys: [S.optimisedVideoBehaviour.key, S.convertedVideoBehaviour.key]),
                SettingsPanel("saving.pdf", Strings.text("Destination"), kind: .pdf, keys: [S.optimisedPDFBehaviour.key]),
                SettingsPanel("saving.audio", Strings.text("Destination"), kind: .audio, keys: [S.optimisedAudioBehaviour.key, S.convertedAudioBehaviour.key]),
                SettingsPanel("saving.paths", Strings.text("File names and folders"), keys: [S.sameFolderNameTemplate.key, S.specificFolderTemplate.key]),
                SettingsPanel("saving.backups", Strings.text("Originals"), keys: [S.backupRetentionDays.key]),
            ]
        case .results:
            return [
                SettingsPanel(
                    "results.floating", Strings.text("Floating results"), symbol: "rectangle.stack", switchKey: S.showFloatingResults.key,
                    keys: [
                        S.floatingResultsCorner.key, S.followCursorScreen.key, S.autoHideFloatingResults.key, S.autoHideFloatingResultsAfter.key,
                        S.autoHideClipboardResultAfter.key, S.batchWindowFrom.key,
                    ]
                ),
            ]
        case .shortcuts:
            return [SettingsPanel("general.keys", Strings.text("Global shortcuts"), keys: [S.cardKeysUnderPointer.key])]
        case .uploads:
            return [SettingsPanel("uploads.targets", nil, keys: [S.uploadTargets.key, S.uploadTarget.key, S.uploadAutomatically.key])]
        case .agents:
            return [SettingsPanel(
                "agents.permissions", Strings.text("What agents may do without asking"),
                keys: [S.allowOverwriteOriginals.key, S.allowDeleteBackups.key, S.allowRunScripts.key, S.allowSettingsChanges.key, S.allowUploads.key]
            )]
        case .general:
            return [
                SettingsPanel("general.menuBar", Strings.text("Menu bar"), keys: [S.showMenubarIcon.key, S.showInScreenshots.key]),
                SettingsPanel("general.updates", Strings.text("Updates"), keys: [S.checkForUpdatesAutomatically.key, S.installUpdatesAutomatically.key]),
            ]
        }
    }

    /// The pane and panel that show a registry setting. Every key has exactly one.
    public static func place(of key: String) -> (pane: SettingsPane, panel: SettingsPanel)? {
        for pane in allCases {
            if let panel = pane.panels.first(where: { $0.switchKey == key || $0.keys.contains(key) }) { return (pane, panel) }
        }
        return nil
    }

    /// A pane by its id ("compression"), its title, an id it had before 0.2 ("images",
    /// "floatingResults") or the name of a registry section ("interface", "output"), in any
    /// case, ignoring spaces and dashes. Old links keep working.
    public static func named(_ raw: String) -> SettingsPane? {
        let wanted = normalized(raw)
        guard !wanted.isEmpty else { return nil }
        if let pane = allCases.first(where: { normalized($0.rawValue) == wanted || normalized($0.title) == wanted || normalized($0.englishTitle) == wanted }) {
            return pane
        }
        return aliases[wanted]
    }

    /// The panes before 0.2, registry sections and other words people type.
    static let aliases: [String: SettingsPane] = [
        "mcp": .agents, "agent": .agents, "agentsandmcp": .agents,
        "floating": .results, "floatingresults": .results, "interface": .results, "dropzone": .dragDrop, "draganddrop": .dragDrop,
        "images": .compression, "image": .compression, "video": .compression, "videos": .compression,
        "pdf": .compression, "audio": .compression, "quality": .compression,
        "automatic": .folders, "automation": .folders, "pipelines": .workflows, "pipeline": .workflows,
        "output": .saving, "menubar": .general,
        "advanced": .general, "updates": .general, "backups": .saving, "hotkeys": .shortcuts, "keyboardshortcuts": .shortcuts,
    ]

    static func normalized(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// The note under a panel, when it needs one.
    public func footer(for panel: SettingsPanel) -> String? {
        switch panel.id {
        case "agents.permissions":
            return Strings.text("The MCP server checks every request from an agent against these switches, and the app checks it again. They start off. They bind agents that use MCP only: anything running as you, an agent with a shell too, can use the esclop command line, which acts for you without these limits.")
        default:
            return nil
        }
    }
}

/// One feature in a pane: a heading, an optional switch that turns it on or off, and its
/// settings, shown under the heading or, when it is collapsible, when it is opened.
public struct SettingsPanel: Identifiable, Hashable, Sendable {
    public let id: String
    /// Nil for a group that supplies its own heading.
    public let title: String?
    public let symbol: String?
    /// The switch in the panel's heading: on turns the feature on. Not among `keys`.
    public let switchKey: String?
    public let kind: MediaKind?
    public let keys: [String]
    /// A panel with a switch always opens and closes; one without does when this is set.
    let opensAndCloses: Bool

    init(_ id: String, _ title: String?, symbol: String? = nil, switchKey: String? = nil, collapsible: Bool = false, kind: MediaKind? = nil, keys: [String]) {
        self.id = id
        self.title = title
        self.symbol = symbol
        self.switchKey = switchKey
        self.kind = kind
        self.keys = keys
        opensAndCloses = collapsible
    }

    /// True when the panel shows its settings only once it is opened.
    public var collapsible: Bool { opensAndCloses || switchKey != nil }

    /// Every registry key the panel shows, its switch first.
    public var allKeys: [String] { (switchKey.map { [$0] } ?? []) + keys }
}
