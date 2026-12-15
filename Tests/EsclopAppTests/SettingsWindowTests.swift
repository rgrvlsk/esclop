// SPDX-License-Identifier: GPL-3.0-or-later
//
// The Settings window's logic: every registry setting has a pane, deep links resolve to a pane
// and row, the search reaches every pane, values are checked before they are written, resets
// restore the default, and changes made outside the window (the CLI) show up in it.

import EsclopCore
import EsclopIPC
import EsclopMCP
import EsclopPipelines
@testable import EsclopAppKit
import Foundation
import Testing

@MainActor
@Suite struct SettingsWindowTests {
    let settings = TestSettings()

    func model(onChange: @escaping (String, JSONValue) -> Void = { _, _ in }) -> SettingsViewModel {
        SettingsViewModel(
            provider: RegistrySettingsProvider(store: settings.store), defaults: settings.store.defaults,
            extraRows: SettingsPaneView.extraRows, onChange: onChange
        )
    }

    // MARK: Panes

    @Test func everySettingHasExactlyOnePane() {
        let model = model()
        var seen: [String: SettingsPane] = [:]
        for pane in SettingsPane.allCases {
            for group in model.groups(in: pane) {
                for setting in group.allSettings {
                    #expect(seen[setting.key] == nil, "\(setting.key) is in \(seen[setting.key]?.title ?? "") and \(pane.title)")
                    seen[setting.key] = pane
                }
            }
        }
        #expect(Set(seen.keys) == Set(SettingsRegistry.shared.keys), "every registry setting shows up in a pane")
        for key in SettingsRegistry.shared.keys {
            #expect(SettingsPane.place(of: key)?.pane == seen[key], "\(key) is placed where it is shown")
        }
    }

    @Test func panesTheBriefNames() {
        #expect(SettingsPane.allCases.map(\.title) == [
            "Clipboard", "Folders", "Drag & Drop", "Workflows", "Compression", "Saving",
            "Results", "Shortcuts", "Uploads", "Agents", "General",
        ])
        #expect(model().groups(in: .agents).flatMap(\.settings).map(\.key) == AgentPermission.allCases.map(\.rawValue))
    }

    @Test func everySettingGetsAControl() {
        for descriptor in model().descriptors {
            let control = SettingPresentation.control(for: descriptor)
            if case let .picker(choices) = control {
                #expect(!choices.isEmpty, "\(descriptor.key) has choices")
                #expect(choices.contains { SettingsViewModel.same($0.value, descriptor.defaultValue) }, "\(descriptor.key)'s default is one of its choices")
                for choice in choices {
                    #expect(!choice.label.isEmpty && choice.label.first?.isLowercase == false, "sentence case: \(descriptor.key): \(choice.label)")
                }
            }
            if descriptor.type == .bool { #expect(control == .toggle) }
        }
        let descriptors = model().descriptors
        func control(_ key: String) -> SettingControl? { descriptors.first { $0.key == key }.map(SettingPresentation.control(for:)) }
        #expect(control("imageCompression") == .slider(range: 0 ... 100, step: 1, format: .plain))
        #expect(control("imageDirs") == .folders)
        #expect(control("clipboardIgnoredAppBundleIds") == .apps)
        #expect(control("formatsToConvertToJPEG") == .extensions)
        #expect(control("maxImageSizeMB") == .number(unit: "MB", step: 1))
    }

    /// The video encoder picker leaves out what this ffmpeg lacks (x264 and x265 in the LGPL
    /// build); the CLI and agents still see every choice.
    @Test func thePickerHidesTheEncodersThisFFmpegLacks() {
        let model = model()
        func encoders() -> [String] {
            guard case let .picker(choices)? = model.descriptor("videoEncoder").map(SettingPresentation.control(for:)) else { return [] }
            return choices.compactMap(\.value.stringValue)
        }
        #expect(encoders().contains("libx264"))
        model.hiddenChoices["videoEncoder"] = ["libx264", "libx265"]
        #expect(!encoders().contains("libx264") && !encoders().contains("libx265"))
        #expect(encoders().contains("h264_videotoolbox"))
        #expect(model.provider.descriptors().first { $0.key == "videoEncoder" }?.choices?.contains("libx264") == true)
        // A saved hidden choice stays listed, so the picker shows what is saved.
        model.set("videoEncoder", to: .string("libx265"))
        model.reload()
        #expect(encoders().contains("libx265") && !encoders().contains("libx264"))
    }

    @Test func choicesReadAsWords() {
        #expect(SettingPresentation.label(for: "bottomRight") == "Bottom right")
        #expect(SettingPresentation.label(for: "sameFolder") == "Next to the original")
        #expect(SettingPresentation.label(for: "somethingNew") == "Something new")
        let dpi = model().descriptor("pdfDPI")!
        #expect(SettingPresentation.display(.int(0), for: dpi) == "Automatic")
        #expect(SettingPresentation.display(.double(0.5), for: model().descriptor("downscaleFactor")!) == "50 %")
    }

    // MARK: Deep links

    func route(_ link: String) -> SettingsRoute? {
        let model = model()
        return SettingsRoute(url: URL(string: link)!, paneOf: model.pane(of:))
    }

    @Test func deepLinks() {
        #expect(route("esclop://settings") == SettingsRoute())
        #expect(route("esclop://settings/compression") == SettingsRoute(pane: .compression))
        #expect(route("esclop://settings/images") == SettingsRoute(pane: .compression, kind: .image), "a pane before 0.2 still opens")
        #expect(route("esclop://settings/Floating%20results") == SettingsRoute(pane: .results))
        #expect(route("esclop://settings/clipboard") == SettingsRoute(pane: .clipboard))
        #expect(route("esclop://settings/mcp") == SettingsRoute(pane: .agents))
        #expect(route("esclop://settings/interface") == SettingsRoute(pane: .results), "a registry section names its pane")
        #expect(route("esclop://settings/imageCompression") == SettingsRoute(pane: .compression, row: "imageCompression"))
        #expect(route("esclop://settings/images/imageCompression") == SettingsRoute(pane: .compression, row: "imageCompression"))
        #expect(route("esclop://settings/video/imageDirs") == SettingsRoute(pane: .folders, row: "imageDirs"), "the row's own pane wins over a stale one")
        #expect(route("esclop://settings/agents?highlight=allowRunScripts") == SettingsRoute(pane: .agents, row: "allowRunScripts"))
        #expect(route("esclop://settings/hotkey.optimiseClipboard") == SettingsRoute(pane: .shortcuts, row: "hotkey.optimiseClipboard"))
        #expect(route("esclop://settings/sameFolderNameTemplate") == SettingsRoute(pane: .saving, row: "sameFolderNameTemplate"))
        #expect(route("esclop://results/recent") == nil)
        #expect(route("https://settings/images") == nil)
    }

    @Test func everyRowHasALinkThatLeadsBack() throws {
        let model = model()
        for row in model.descriptors.map(\.key) + SettingsPaneView.extraRows.map(\.id) {
            let link = try #require(model.link(to: row))
            #expect(SettingsRoute(url: link, paneOf: model.pane(of:)) == SettingsRoute(pane: model.pane(of: row), row: row), "\(link)")
        }
        #expect(model.link(to: "allowRunScripts")?.absoluteString == "esclop://settings/agents/allowRunScripts")
    }

    @Test func refusalsLinkToTheirSwitch() throws {
        // The link in the agent refusal messages must open the right row.
        let model = model()
        for permission in AgentPermission.allCases {
            let link = try #require(URL(string: "esclop://settings/agents/\(permission.rawValue)"))
            #expect(SettingsRoute(url: link, paneOf: model.pane(of:)) == SettingsRoute(pane: .agents, row: permission.rawValue))
        }
    }

    @Test func openingALinkSelectsPaneAndRow() {
        let model = model()
        model.open(SettingsRoute(pane: .compression, row: "pdfDPI"))
        #expect(model.pane == .compression)
        #expect(model.highlighted == "pdfDPI")
        #expect(model.mediaKind == .pdf)
        model.open(SettingsRoute(pane: nil, row: nil))
        #expect(model.pane == .compression, "a bare link keeps the pane")
        model.open(SettingsRoute(pane: .folders, row: "enableAutomaticVideoOptimisations"))
        #expect(model.expanded.contains("folders.types"))
        model.open(SettingsRoute(pane: .folders, row: "watchedFolderRules"))
        #expect(model.pane == .folders)
        #expect(model.highlighted == "imageDirs", "and marked where they are edited")
    }

    @Test func oldLinksReachTheVisibleMediaTypeAndPanel() throws {
        let model = model()
        for (old, key, destination, kind) in [
            ("general", "convertedVideoBehaviour", SettingsPane.saving, MediaKind.video),
            ("advanced", "audioCompression", .compression, .audio),
            ("automatic", "maxPDFFileCount", .folders, .pdf),
            ("results", "imageCompression", .compression, .image),
        ] {
            let url = try #require(URL(string: "esclop://settings/\(old)/\(key)"))
            model.open(try #require(SettingsRoute(url: url, paneOf: model.pane(of:))))
            #expect(model.pane == destination)
            #expect(model.mediaKind == kind)
            #expect(model.visibleGroups(in: destination).contains { $0.panel.keys.contains(key) && model.isOpen($0.panel) })
        }
        model.open(try #require(route("esclop://settings/audio")))
        #expect(model.mediaKind == .audio)
        #expect(route("esclop://settings/automatic")?.pane == .folders)
        #expect(route("esclop://settings/advanced")?.pane == .general)
        model.query = "pipelines"
        #expect(model.hits.contains { $0.pane == .workflows })
    }

    @Test func oneFolderCombinesInactiveMembershipsAndWorkflowOnlyPaths() throws {
        let temp = TempDir()
        let store = PipelineStore(directory: temp.url, useTrash: false)
        let model = model()
        let folder = temp.url.path
        let other = temp.url.appendingPathComponent("Second").path
        let editor = PipelineEditorModel(store: store)
        model.editor = editor
        model.openWorkflow(.new, source: .folder(folder))
        editor.draft.name = "A"
        editor.draft.triggers.append(.folder(other))
        editor.save()
        #expect(editor.failure == nil)
        model.set("imageDirs", to: .array([.string(folder + "/.")]))
        model.set("videoDirs", to: .array([.string(folder)]))
        model.set("enableAutomaticImageOptimisations", to: .bool(false))
        model.set("enableAutomaticVideoOptimisations", to: .bool(true))
        let targets = model.folderTargets
        let matched = targets.filter { $0.folder == WatchPlan.canonical(folder) }
        #expect(matched.count == 1)
        let target = try #require(matched.first)
        #expect(target.kinds == [.video])
        #expect(targets.contains { $0.folder == WatchPlan.canonical(other) && $0.kinds.isEmpty && $0.pipeline == "A" })
        let limits: (MediaKind) -> (min: Int, max: Int) = { _ in (0, 10) }
        #expect(WatchPlan.sample(.image, target: target, patterns: [], limits: limits) == .pipeline("A", .image))
        #expect(WatchPlan.sample(.image, target: target, patterns: ["*.jpg"], limits: limits) == .skip(.ignored))
        var plain = target
        plain.pipeline = nil
        plain.pipelineKinds = []
        #expect(WatchPlan.sample(.video, target: plain, patterns: [], limits: limits) == .skip(.tooLarge))
        #expect(WatchPlan.sample(.image, target: plain, patterns: [], limits: limits) == .skip(.notWatched))
        plain.rules = FolderRules(folder: folder, maxPixels: 1200)
        #expect(WatchPlan.sample(.video, target: plain, patterns: [], limits: { _ in (0, .max) }) == .skip(.tooManyPixels))
    }

    @Test func sourceEditsRefreshCleanWorkflowsAndProtectDrafts() throws {
        let temp = TempDir()
        let store = PipelineStore(directory: temp.url, useTrash: false)
        let model = model()
        let editor = PipelineEditorModel(store: store)
        model.editor = editor
        model.openWorkflow(.new, source: .clipboard)
        editor.draft.name = "Web"
        editor.draft.hotkey = "ctrl+alt+cmd+b"
        editor.draft.icon = "globe"
        editor.save()
        #expect(try store.load("Web").hotkey == "ctrl+alt+cmd+b")
        #expect(try store.load("Web").icon == "globe")
        model.query = "Web"
        let found = try #require(model.hits.first { $0.id == "workflow.Web" })
        model.open(SettingsRoute(pane: .shortcuts))
        model.open(found)
        #expect(editor.settingsOrigin == .shortcuts)
        #expect(editor.selection == .saved("Web"))
        try model.setTrigger(.dropZone, on: "Web", enabled: true)
        #expect(editor.draft.has(.dropZone))
        #expect(!editor.hasChanges)
        editor.draft.name = "Draft"
        #expect(throws: (any Error).self) { try model.setTrigger(.clipboard, on: "Web", enabled: false) }
        #expect(try store.load("Web").triggers.contains(.clipboard))
        model.openWorkflow(.template(try #require(editor.templates.first).name))
        #expect(editor.pendingSelection != nil)
        #expect(editor.draft.name == "Draft")
    }

    @Test func folderCollisionUsesTheSameWinnerInPreviewAndEditor() throws {
        let temp = TempDir()
        let editor = PipelineEditorModel(store: PipelineStore(directory: temp.url, useTrash: false))
        let model = model()
        model.editor = editor
        let path = temp.url.path
        for name in ["Flow 10", "Flow 2"] {
            model.openWorkflow(.new, source: .folder(path))
            editor.draft.name = name
            editor.save()
            #expect(editor.failure == nil)
        }
        let target = try #require(model.folderTargets.first { $0.folder == WatchPlan.canonical(path) })
        #expect(target.pipeline == "Flow 2")
        #expect(editor.triggerConflict?.contains("Flow 2") == true)
        try model.setTrigger(.folder(path), on: "Flow 2", enabled: false)
        #expect(editor.triggerConflict == nil)
        #expect(model.folderTargets.first { $0.folder == target.folder }?.pipeline == "Flow 10")
    }

    // MARK: Search

    @Test func searchFindsAcrossPanes() {
        let model = model()
        model.query = "video"
        let panes = Set(model.hits.map(\.pane))
        #expect(panes.isSuperset(of: [.compression, .folders]), "the video folders and the video settings")
        model.query = "shortcut"
        #expect(model.hits.map(\.id).contains("hotkey.optimiseClipboard"))
        model.query = "agents overwrite"
        #expect(model.hits.map(\.id) == ["allowOverwriteOriginals"])
        model.query = "loudness LUFS"
        #expect(model.hits.map(\.id).contains("loudnessTarget"))
        model.query = "  "
        #expect(model.hits.isEmpty)
        model.query = "zzznothing"
        #expect(model.hits.isEmpty)
    }

    @Test func searchByPaneName() {
        let model = model()
        model.query = "compression"
        #expect(model.hits.count >= model.groups(in: .compression).flatMap(\.allSettings).count)
    }

    // MARK: Writing

    @Test func validValuesAreWrittenThroughTheRegistry() throws {
        var changes: [String] = []
        let model = model { key, _ in changes.append(key) }
        #expect(model.set("imageCompression", text: "55"))
        #expect(try SettingsRegistry.shared.get("imageCompression", in: settings.store) == .int(55))
        #expect(model.value("imageCompression") == .int(55))
        #expect(model.set("floatingResultsCorner", to: .string("topLeft")))
        #expect(EsclopSettings.floatingResultsCorner.value(in: settings.store) == .topLeft)
        #expect(model.set("imageDirs", to: .array(["~/Desktop", "~/Screen, shots"])))
        #expect(EsclopSettings.imageDirs.value(in: settings.store) == ["~/Desktop", "~/Screen, shots"], "a comma inside a folder name survives")
        #expect(changes == ["imageCompression", "floatingResultsCorner", "imageDirs"])
    }

    @Test func invalidValuesAreRefusedAndExplained() {
        let model = model()
        #expect(model.problem("imageCompression", text: "101") != nil)
        #expect(model.problem("imageCompression", text: "abc") != nil)
        #expect(model.problem("imageCompression", text: "40") == nil)
        #expect(model.problem("pdfDPI", text: "120") != nil, "only the listed resolutions")
        #expect(model.problem("pdfDPI", text: "150") == nil)
        #expect(!model.set("imageCompression", text: "101"))
        #expect(model.errors["imageCompression"] == "Must be at most 100, got 101", "the row names the setting; the error does not repeat the key")
        #expect(EsclopSettings.imageCompression.value(in: settings.store) == 30, "nothing was written")
        #expect(model.set("imageCompression", text: "31"))
        #expect(model.errors["imageCompression"] == nil, "a good value clears the error")
    }

    @Test func resetRestoresTheDefault() {
        let model = model()
        #expect(!model.isModified("gifFPS"))
        model.set("gifFPS", text: "24")
        #expect(model.isModified("gifFPS"))
        model.reset("gifFPS")
        #expect(!model.isModified("gifFPS"))
        #expect(!EsclopSettings.gifFPS.isSet(in: settings.store), "the stored value is gone, so a new default would apply")
        #expect(model.value("gifFPS") == .int(15))
    }

    @Test func resetAllTurnsAgentPermissionsOff() {
        let model = model()
        model.set("allowRunScripts", to: .bool(true))
        model.set("videoCompression", text: "80")
        model.resetAll()
        #expect(!EsclopSettings.allowRunScripts.value(in: settings.store))
        #expect(EsclopSettings.videoCompression.value(in: settings.store) == 50)
        #expect(!model.descriptors.contains { model.isModified($0.key) })
    }

    @Test func dependentRowsFollowTheirSwitch() {
        let model = model()
        #expect(model.isEnabled("targetVideoFPS"))
        model.set("capVideoFPS", to: .bool(false))
        #expect(!model.isEnabled("targetVideoFPS"))
        #expect(!model.isEnabled("specificFolderTemplate"), "no kind of file goes to a specific folder by default")
        model.set("optimisedPDFBehaviour", to: .string("specificFolder"))
        #expect(model.isEnabled("specificFolderTemplate"))
        #expect(!model.isEnabled("sameFolderNameTemplate"))
        model.set("convertedImageBehaviour", to: .string("sameFolder"))
        #expect(model.isEnabled("sameFolderNameTemplate"))
    }

    // MARK: Staying in sync

    @Test func changesFromTheCommandLineShowUp() async {
        let model = model()
        // What `esclop settings set` does: write the registry in the same suite, from elsewhere.
        try? SettingsRegistry.shared.set("videoCompression", text: "77", in: settings.store)
        #expect(await eventually { model.value("videoCompression") == .int(77) })
        try? SettingsRegistry.shared.reset("videoCompression", in: settings.store)
        #expect(await eventually { model.value("videoCompression") == .int(50) })
    }

    @Test func changesFromAnotherProcessShowUp() async throws {
        let suite = try #require(settings.store.suiteName)
        let model = model()
        let defaults = Process()
        defaults.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        defaults.arguments = ["write", suite, "gifFPS", "-int", "12"]
        try defaults.run()
        defaults.waitUntilExit()
        #expect(await eventually { model.value("gifFPS") == .int(12) })
    }

    @Test func shellQuoting() {
        #expect(SettingRow.shellQuoted("55") == "55")
        #expect(SettingRow.shellQuoted("%f-optimised") == "%f-optimised")
        #expect(SettingRow.shellQuoted("[\"~/My Shots\"]") == "'[\"~/My Shots\"]'")
        #expect(SettingRow.shellQuoted("it's") == "\"it's\"", "an apostrophe alone reads better in double quotes")
        #expect(SettingRow.shellQuoted("it's \"$5\"") == "'it'\\''s \"$5\"'")
    }
}

/// Settings › General › Import… asks before a file turns on permissions, naming each.
@MainActor
@Suite struct SettingsImportTests {
    /// A refused file says why in the person's language; the CLI's English stays out.
    @Test func aRefusedImportSaysWhyInCatalan() throws {
        let ca = Locale(identifier: "ca")
        func reason(_ json: String) -> String? {
            do { _ = try SettingsFile.read(Data(json.utf8)) } catch let EsclopError.invalidArgument(reason) { return reason } catch {}
            return nil
        }
        let notOurs = try #require(reason("{}"))
        #expect(SettingsFilePanels.importFailure(notOurs, locale: ca) == "Aquest no és un fitxer de configuració exportat per L’Esclop. No s’ha canviat res.")
        let wrong = try #require(reason(#"{"format": "esclop-settings", "version": 1, "settings": {"batchWindowFrom": "many"}}"#))
        let said = SettingsFilePanels.importFailure(wrong, locale: ca)
        #expect(said.hasPrefix("El valor del fitxer per a «") && !said.contains("batchWindowFrom") && !said.contains("value"), "\(said)")
        #expect(SettingsFilePanels.importFailure("Something else.", locale: ca).hasSuffix("\n\nSomething else."))
    }

    /// An agent's name with words in it is translated.
    @Test func agentNamesSpeakTheLanguage() throws {
        let codex = try #require(AgentCatalog.all.first { $0.id == "codex" })
        #expect(Strings.text(codex.name, locale: Locale(identifier: "ca")) == "Codex CLI i ChatGPT desktop")
        #expect(Strings.text(codex.name, locale: Locale(identifier: "en")) == "Codex CLI and ChatGPT desktop")
    }

    @Test func theQuestionNamesEachPermission() {
        let en = SettingsFilePanels.permissionsQuestion(["allowRunScripts", "allowUploads", "uploadAutomatically", "uploadTargets"], locale: Locale(identifier: "en"))
        #expect(en.title == "This file turns on permissions")
        #expect(en.detail == "• Agents may run scripts\n• Agents may upload files\n• Upload automatically\n• Upload targets\n\nTurn them on only if you made this file or trust whoever did.")
        let ca = SettingsFilePanels.permissionsQuestion(["allowRunScripts", "uploadTargets"], locale: Locale(identifier: "ca"))
        #expect(ca.title == "Aquest fitxer activa permisos")
        #expect(ca.detail.hasPrefix("• Els agents poden executar scripts\n• Destins de pujada\n\n"))
    }

    @Test func theOutcomeSaysWhatWasLeftOff() {
        var read = SettingsFile.Read(values: ["batchWindowFrom": 6], unknown: ["fromTheFuture"], permissions: ["allowUploads"], version: 2)
        let nothing = SettingsFilePanels.outcome(read, allowedPermissions: false, locale: Locale(identifier: "en"))
        #expect(nothing.title == "Nothing to change")
        #expect(nothing.detail.hasPrefix("This Mac already has every setting in the file.\n"))
        read.changed = ["batchWindowFrom", "gifFPS"]
        read.unkept = ["gifFPS"]
        let done = SettingsFilePanels.outcome(read, allowedPermissions: false, locale: Locale(identifier: "en"))
        #expect(done.title == "Settings imported")
        #expect(done.detail == """
        Changed: Batch window from, GIF frame rate.
        Not kept, because something on this Mac sets them, such as a configuration profile: GIF frame rate.
        Permissions left off: Agents may upload files.
        A newer version of L’Esclop wrote this file.
        Skipped what this version does not know: fromTheFuture.
        """)
        #expect(SettingsFilePanels.outcome(read, allowedPermissions: true, locale: Locale(identifier: "en")).detail.contains("GIF frame rate.\nA newer"))
        let ca = SettingsFilePanels.outcome(read, allowedPermissions: true, locale: Locale(identifier: "ca"))
        #expect(ca.title == "Opcions importades" && ca.detail.hasPrefix("Han canviat: "))
    }
}
