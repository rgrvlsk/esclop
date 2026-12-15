// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import EsclopCore
import EsclopIPC
import EsclopPipelines
import SwiftUI

extension SettingsViewModel {
    func strings(_ key: String) -> [String] {
        value(key)?.arrayValue?.compactMap(\.stringValue) ?? []
    }

    var folderTargets: [WatchTarget] {
        let memberships = WatchPlan.lists.map { kind, enabled, list in
            (kind, value(enabled.key)?.boolValue == true, strings(list.key))
        }
        let rules = strings(EsclopSettings.watchedFolderRules.key).compactMap {
            try? JSONDecoder().decode(FolderRules.self, from: Data($0.utf8))
        }
        return WatchPlan.targets(memberships: memberships, pipelines: savedWorkflows, rules: rules)
    }

    func setFolder(_ path: String, in key: String, present: Bool) {
        let folder = WatchPlan.canonical(path)
        let before = strings(key)
        let other = before.filter { WatchPlan.canonical($0) != folder }
        if present == (before.count != other.count) { return }
        let after = present ? before + [path] : other
        guard set(key, to: .array(after.map(JSONValue.string))), !present,
              !folderTargets.contains(where: { $0.folder == folder }) else { return }
        // Keep the rules while even one other type or workflow still watches this folder.
        let rules = EsclopSettings.watchedFolderRules.key
        let kept = FolderRules.replacing(FolderRules(folder: path), in: strings(rules))
        if kept != strings(rules) { set(rules, to: .array(kept.map(JSONValue.string))) }
    }
}

struct FolderOverview: View {
    let model: SettingsViewModel
    let actions: SettingsActions
    @Environment(\.screenshotLocation) private var screenshotLocation
    @State private var selected: URL?
    @State private var sample: MediaKind = .image
    @State private var adding = false
    @State private var types: Set<MediaKind> = [.image]
    @State private var paths: [String] = []

    var body: some View {
        let targets = model.folderTargets
        TileSection(Strings.text("New files")) {
            ForEach(targets, id: \.folder) { target in
                let path = PathInput.abbreviate(target.folder.path)
                let status = FolderListEditor.quietStatus(of: path, model: model)
                NavigationRow(title: path, detail: FolderRow.short(status) ?? summary(target),
                              icon: status == .watching ? "folder" : "exclamationmark.triangle") {
                    model.folderDetail = path
                }
            }
            if targets.isEmpty { Text(Strings.text("No folders")).foregroundStyle(Ink.secondary) }
            if let folder = FolderListEditor.unwatched(screenshotLocation, in: targets.map(\.folder.path)) {
                ScreenshotFolderRow(folder: folder) { prepare([folder], kind: .image) }
            }
            Button { choose() } label: { Label(Strings.text("Add Folder…"), systemImage: "plus") }
                .buttonStyle(DashedAddButtonStyle(radius: 12))
            ForEach(WatchPlan.lists.map(\.2.key), id: \.self) { key in
                if let error = model.errors[key] { Text(error).foregroundStyle(Ink.error) }
            }
        }
        .contextMenu {
            ForEach(WatchPlan.lists.map(\.2.key) + [EsclopSettings.watchedFolderRules.key], id: \.self) { key in
                if let setting = model.descriptor(key) {
                    Menu(setting.title) {
                        SettingCommands(descriptor: setting, model: model, actions: actions)
                    }
                }
            }
        }
        .sheet(isPresented: $adding) { addSheet }
        if let target = targets.first(where: { $0.folder == selected }) ?? targets.first {
            TileSection(Strings.text("Try a sample file")) {
                Picker(Strings.text("Folder"), selection: Binding(get: { target.folder }, set: { selected = $0 })) {
                    ForEach(targets, id: \.folder) { item in
                        Text(PathInput.abbreviate(item.folder.path)).tag(item.folder)
                    }
                }
                FolderSample(target: target, kind: $sample, model: model, store: actions.settingsStore)
            }
        }
    }

    private func summary(_ target: WatchTarget) -> String {
        if model.paused { return Strings.text("Paused") }
        var parts: [String] = []
        if let name = target.pipeline {
            parts.append(name + " · " + mediaNames(target.pipelineKinds))
        }
        let ordinary = target.kinds.subtracting(target.pipelineKinds)
        if !ordinary.isEmpty { parts.append(Strings.text("Optimise") + " · " + mediaNames(ordinary)) }
        return parts.isEmpty ? Strings.text("Inactive") : parts.joined(separator: "  ·  ")
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK else { return }
        prepare(panel.urls.map(StringListEditor.abbreviated), kind: model.mediaKind)
    }

    private func prepare(_ paths: [String], kind: MediaKind) {
        self.paths = paths
        types = [kind]
        adding = true
    }

    private var addSheet: some View {
        VStack(alignment: .leading, spacing: Spacing.m) {
            Text(Strings.text("What to optimise")).font(.headline)
            Text(paths.joined(separator: "\n")).lineLimit(4).truncationMode(.middle)
            ForEach(MediaKind.allCases, id: \.self) { kind in
                Toggle(PipelineVocabulary.sectionTitle(kind), isOn: Binding(get: { types.contains(kind) }, set: {
                    if $0 { types.insert(kind) } else { types.remove(kind) }
                }))
            }
            if WatchPlan.lists.contains(where: { types.contains($0.0) && model.value($0.1.key)?.boolValue == false }) {
                Text(Strings.text("Some types are off for all folders. Enable them under Active types in folders."))
                    .foregroundStyle(Ink.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button(Strings.text("Cancel")) { adding = false }.keyboardShortcut(.cancelAction)
                Button(Strings.text("Watch")) {
                    for (kind, _, list) in WatchPlan.lists where types.contains(kind) {
                        for path in paths { model.setFolder(path, in: list.key, present: true) }
                    }
                    selected = paths.first.map(WatchPlan.canonical)
                    adding = false
                }
                .disabled(types.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .frame(width: 350).padding(Spacing.xl).designTint()
    }
}

struct FolderDetail: View {
    let path: String
    let model: SettingsViewModel
    let actions: SettingsActions
    @State private var ignoring = false
    @State private var removing = false

    var body: some View {
        let url = WatchPlan.canonical(path)
        let target = model.folderTargets.first { $0.folder == url }
        let status = FolderListEditor.quietStatus(of: path, model: model)
        Button { model.folderDetail = nil } label: { Label(Strings.text("Folders"), systemImage: "chevron.left") }
        Text(url.lastPathComponent).font(.warmHeading(28)).accessibilityAddTraits(.isHeader)
        TileSection {
            FolderRow(folder: path, status: status, ignoreRules: status == .watching || status == .notWatching ? { ignoring = true } : nil,
                      remove: target?.pipeline == nil && target != nil ? { removing = true } : nil)
        }
        .sheet(isPresented: $ignoring) { IgnoreRulesEditor(folder: path) { ignoring = false }.designTint() }
        .confirmationDialog(Strings.format("Stop watching %@?", path), isPresented: $removing, titleVisibility: .visible) {
            Button(Strings.text("Stop Watching"), role: .destructive) {
                for (_, _, list) in WatchPlan.lists { model.setFolder(path, in: list.key, present: false) }
                model.folderDetail = nil
            }
        }
        TileSection(Strings.text("What to optimise")) {
            ForEach(WatchPlan.lists, id: \.0) { kind, enabled, list in
                let member = model.strings(list.key).contains { WatchPlan.canonical($0) == url }
                HStack {
                    if let setting = model.descriptor(list.key) {
                        Toggle(PipelineVocabulary.sectionTitle(kind), isOn: Binding(get: { member }, set: { model.setFolder(path, in: list.key, present: $0) }))
                            .toggleStyle(WarmCheckboxStyle())
                            .fixedSize()
                            .settingMenu(setting, model: model, actions: actions)
                    }
                    Spacer()
                    if let target, target.pipelineKinds.contains(kind), let name = target.pipeline {
                        Button(name) { model.openWorkflow(.saved(name)) }
                    } else if model.value(enabled.key)?.boolValue == false {
                        Button(Strings.text("Off for all folders")) { model.open(SettingsRoute(row: enabled.key)) }
                    } else {
                        Text(member ? Strings.text("Optimise") : Strings.text("Ignore")).foregroundStyle(Ink.secondary)
                    }
                }
                if let error = model.errors[list.key] { Text(error).foregroundStyle(Ink.error) }
            }
            Button(SettingsPane.compression.title) { model.open(SettingsRoute(pane: .compression)) }
            if target?.pipeline != nil {
                PanelFooter(text: Strings.text("The workflow takes priority. The checkboxes apply when it has no steps for that type."))
            }
        }
        SourceWorkflows(model: model, trigger: .folder(path))
        if target != nil {
            TileSection(Strings.text("Exceptions")) {
                FolderRulesRow(folder: path, pixels: true, model: model)
            }
        }
    }
}

/// A hypothetical new file. Do not read an unapproved folder to draw the settings window.
struct FolderSample: View {
    let target: WatchTarget
    @Binding var kind: MediaKind
    let model: SettingsViewModel
    let store: SettingsStore?
    @State private var patterns: [String] = []

    var body: some View {
        let file = kind.sample
        let status = FolderListEditor.quietStatus(of: target.folder.path, model: model)
        let approved = model.watchedFolders?.statuses[target.folder] == .watching
        let decision = store.map { store in
            WatchPlan.sample(kind, target: target, patterns: patterns, limits: RequestFactory(settings: store).sizeLimits(for:))
        }
        HStack {
            Picker(Strings.text("Sample"), selection: $kind) {
                ForEach(MediaKind.allCases, id: \.self) { type in
                    Text(type.sample.name).tag(type)
                }
            }
            .labelsHidden()
            .frame(maxWidth: 160)
            Text(ByteCountFormatter.string(fromByteCount: Int64(file.bytes), countStyle: .decimal)).foregroundStyle(Ink.secondary)
            Image(systemName: "arrow.right").foregroundStyle(Ink.secondary).accessibilityHidden(true)
            if model.paused {
                Text(Strings.text("Paused"))
            } else if let problem = FolderRow.short(status) {
                Text(problem).foregroundStyle(Ink.warm)
            } else if let decision {
                switch decision {
                case let .pipeline(name, _):
                    Button(name) { model.openWorkflow(.saved(name)) }
                        .help(name)
                case .optimise:
                    Button(Strings.text("Optimise")) { model.open(SettingsRoute(pane: .compression, kind: kind)) }
                        .help(SettingsPane.compression.title)
                case .skip(.tooLarge), .skip(.tooSmall): Text(Strings.text("Outside size limits"))
                case .skip(.notWatched): Text(Strings.text("Ignore"))
                case .skip: Text(Strings.text("Excluded"))
                }
            }
        }
        .task(id: approved ? target.folder.appendingPathComponent(file.name) : nil) {
            patterns = []
            guard approved else { return }
            let folder = target.folder, type = kind
            let rules = await Task.detached { IgnoreFile.patterns(in: folder, for: type) }.value
            if !Task.isCancelled { patterns = rules }
        }
        if status == .watching, !model.paused, case let .pipeline(name, _) = decision,
           let workflow = model.savedWorkflows.first(where: { $0.name == name }) {
            Text(workflow.steps(for: kind).map { PipelineVocabulary.stepTitle($0.name) }.joined(separator: " → "))
                .font(.callout).foregroundStyle(Ink.secondary)
        }
    }
}

extension WatchPlan {
    static func sample(_ kind: MediaKind, target: WatchTarget, patterns: [String], limits: (MediaKind) -> (min: Int, max: Int)) -> WatchDecision {
        let file = kind.sample
        let decision = decide(target.folder.appendingPathComponent(file.name), targets: [target], size: file.bytes, isMarked: false,
                              justWritten: false, ignored: IgnoreFile.ignores(file.name, patterns: patterns), limits: limits)
        if decision.kind != nil, let skip = target.rules?.skip(longerSide: file.pixels) { return .skip(skip) }
        return decision
    }
}
