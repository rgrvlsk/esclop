// SPDX-License-Identifier: GPL-3.0-or-later

import EsclopCore
import EsclopIPC
import EsclopPipelines
import SwiftUI

extension PipelineTrigger {
    func matchesSource(_ other: PipelineTrigger) -> Bool {
        guard case let .folder(a) = self, case let .folder(b) = other else { return self == other }
        return WatchPlan.canonical(a) == WatchPlan.canonical(b)
    }

    var sourceTitle: String {
        switch self {
        case let .folder(path): PathInput.abbreviate(path)
        case .clipboard: SettingsPane.clipboard.title
        case .dropZone: Strings.text("Drop zone")
        case .presetZone: Strings.text("Preset zones")
        default: PipelineVocabulary.triggerTitle(name)
        }
    }
}

extension PipelineEditorModel {
    /// Folders select once per path. Clipboard and drop select by file type.
    var triggerConflict: String? {
        guard !isTemplate else { return nil }
        let current = check.pipeline
        for trigger in draft.triggers {
            let others = saved.compactMap { entry -> Pipeline? in
                guard selection != .saved(entry.name), let other = entry.pipeline,
                      other.triggers.contains(where: trigger.matchesSource) else { return nil }
                return other
            }
            guard let first = others.first else { continue }
            if case .folder = trigger {
                let winner = draft.name.localizedStandardCompare(first.name) == .orderedAscending ? draft.name : first.name
                return Strings.format("Several workflows watch %@. Only “%@” runs there.", trigger.sourceTitle, winner)
            }
            if trigger == .clipboard || trigger == .dropZone, let current,
               let match = others.first(where: { other in
                   MediaKind.allCases.contains { !current.steps(for: $0).isEmpty && !other.steps(for: $0).isEmpty }
               }) {
                return Strings.format("%@ also uses “%@”. The first compatible workflow in name order runs.", trigger.sourceTitle, match.name)
            }
        }
        return nil
    }
}

extension SettingsViewModel {
    func openWorkflow(_ selection: PipelineEditorModel.Selection, source: PipelineTrigger? = nil) {
        guard let editor else { return }
        closeStandaloneEditor?()
        editor.reload()
        let resume = editor.selection == .new && selection == .new
        editor.request(selection)
        if let source, !resume, editor.selection == .new, editor.pendingSelection == nil {
            editor.setShowsText(false)
            editor.draft.triggers = [source]
        }
        editor.settingsOrigin = pane
        pane = .workflows
        highlighted = nil
    }

    /// Keep a file's comments when only a trigger changes. A dirty editor must never save an
    /// older trigger list over the change.
    func setTrigger(_ trigger: PipelineTrigger, on name: String, enabled: Bool) throws {
        if let editor, editor.selection == .saved(name), editor.hasChanges {
            throw EsclopError.invalidArgument(Strings.text("Save or discard the workflow changes first."))
        }
        guard let store = pipelines else { throw EsclopError.invalidArgument(Strings.text("Workflow storage is unavailable.")) }
        if enabled {
            try store.attach(trigger, to: name)
        } else {
            _ = try store.detach(trigger, from: name)
        }
        editor?.reload()
    }
}

struct WorkflowList: View {
    let model: SettingsViewModel

    var body: some View {
        if let editor = model.editor {
            TileSection(Strings.text("My workflows"), id: "workflows.list") {
                if editor.selection == .new {
                    NavigationRow(title: editor.draft.name, detail: Strings.text("Unsaved changes"), icon: "pencil") {
                        model.openWorkflow(.new)
                    }
                }
                ForEach(editor.saved, id: \.name) { entry in
                    let dirty = editor.selection == .saved(entry.name) && editor.hasChanges
                    NavigationRow(title: entry.name, detail: dirty ? Strings.text("Unsaved changes") : summary(entry.pipeline),
                                  icon: entry.pipeline?.icon ?? (entry.pipeline == nil ? "exclamationmark.triangle" : "wand.and.stars")) {
                        model.openWorkflow(.saved(entry.name))
                    }
                }
                if editor.selection != .new {
                    Button { model.openWorkflow(.new) } label: { Label(Strings.text("New workflow"), systemImage: "plus") }
                        .buttonStyle(PillButtonStyle(prominent: true, compact: true))
                }
            }
            TileSection(Strings.text("Templates")) {
                ForEach(editor.templates) { template in
                    let steps = template.sections.flatMap(\.steps).map { PipelineVocabulary.stepTitle($0.name) }
                    NavigationRow(title: PipelineVocabulary.exampleTitle(template.name), detail: steps.joined(separator: " → "),
                                  icon: template.icon ?? "wand.and.stars") {
                        model.openWorkflow(.template(template.name))
                    }
                }
            }
            TileSection(Strings.text("When they run")) {
                DisclosureGroup(Strings.text("Sources and shortcuts")) {
                    ForEach(PipelineTriggersSection.simple, id: \.self) { trigger in
                        let names = model.savedWorkflows.filter { $0.triggers.contains(trigger) }.map(\.name)
                        LabeledContent(trigger.sourceTitle, value: names.isEmpty ? "—" : names.joined(separator: ", "))
                    }
                    ForEach([SettingsPane.folders, .shortcuts], id: \.self) { pane in
                        Button(pane.title) { model.open(SettingsRoute(pane: pane)) }
                    }
                }
            }
        }
    }

    private func summary(_ pipeline: Pipeline?) -> String {
        guard let pipeline else { return Strings.text("Has errors") }
        let sources = pipeline.triggers.map(\.sourceTitle) + [pipeline.hotkey].compactMap { $0 }
        return sources.isEmpty ? Strings.text("Manually") : sources.joined(separator: " · ")
    }
}

struct WorkflowDetail: View {
    let model: SettingsViewModel
    let editor: PipelineEditorModel
    @State private var confirmingDelete = false

    var body: some View {
        PipelineDetailView(model: editor, delete: saved ? { confirmingDelete = true } : nil, back: {
            model.pane = editor.settingsOrigin ?? .workflows
            editor.settingsOrigin = nil
        })
        .modifier(EditorQuestions(model: editor, confirmingDelete: $confirmingDelete, embedded: true))
        .onDisappear { editor.discardTry() }
    }

    private var saved: Bool {
        if case .saved = editor.selection { return true }
        return false
    }
}

struct WorkflowShortcuts: View {
    let model: SettingsViewModel

    var body: some View {
        TileSection(Strings.text("Workflows")) {
            ForEach(model.savedWorkflows) { pipeline in
                NavigationRow(title: pipeline.name, detail: pipeline.hotkey ?? Strings.text("No shortcut"), icon: "keyboard") {
                    model.openWorkflow(.saved(pipeline.name))
                }
            }
            Button(Strings.text("Workflows")) { model.open(SettingsRoute(pane: .workflows)) }
        }
    }
}

struct SourceWorkflows: View {
    let model: SettingsViewModel
    let trigger: PipelineTrigger
    @State private var pending: Pipeline?
    @State private var failure: String?

    private var newTitle: String {
        model.editor?.hasChanges == true ? Strings.text("Resume editing…") : Strings.text("New workflow")
    }

    private func createOrResume() {
        if let editor = model.editor, editor.hasChanges, let selection = editor.selection {
            model.openWorkflow(selection)
        } else {
            model.openWorkflow(.new, source: trigger)
        }
    }

    var body: some View {
        let saved = model.savedWorkflows
        let attached = saved.filter { $0.triggers.contains(where: trigger.matchesSource) }
        let available = saved.filter { !$0.triggers.contains(where: trigger.matchesSource) }
        TileSection(Strings.text("Workflows")) {
            ForEach(attached) { pipeline in
                HStack {
                    NavigationRow(title: pipeline.name, detail: mediaNames(pipeline.kinds), icon: pipeline.icon ?? "wand.and.stars") {
                        model.openWorkflow(.saved(pipeline.name))
                    }
                    RoundIconButton(symbol: "minus.circle", help: Strings.text("Detach workflow")) { pending = pipeline }
                        .accessibilityLabel(Strings.format("Detach “%@”", pipeline.name))
                }
            }
            if attached.count > 1 {
                if case .folder = trigger {
                    PanelFooter(text: Strings.format("Several workflows watch %@. Only “%@” runs there.", trigger.sourceTitle, attached[0].name))
                } else {
                    PanelFooter(text: Strings.text("The first compatible workflow in name order runs."))
                }
            }
            if trigger == .clipboard || trigger == .dropZone {
                LabeledContent(Strings.text("Without a matching workflow")) {
                    Button(Strings.text("Optimise")) { model.open(SettingsRoute(pane: .compression)) }
                }
            }
            if available.isEmpty {
                Button(action: createOrResume) {
                    Label(newTitle, systemImage: model.editor?.hasChanges == true ? "pencil" : "plus")
                }
                .buttonStyle(DashedAddButtonStyle(radius: 12))
            } else {
                Menu(Strings.text("Add workflow")) {
                    Button(newTitle, action: createOrResume)
                    Divider()
                    ForEach(available) { workflow in Button(workflow.name) { pending = workflow } }
                }
                .fixedSize()
            }
            if let failure { Text(failure).foregroundStyle(Ink.error) }
        }
        .confirmationDialog(Strings.text("Change automatic workflows?"), isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { pipeline in
            let existing = pipeline.triggers.first(where: trigger.matchesSource)
            Button(Strings.format(existing == nil ? "Attach “%@” to %@" : "Detach “%@” from %@", pipeline.name, trigger.sourceTitle)) {
                do {
                    try model.setTrigger(existing ?? trigger, on: pipeline.name, enabled: existing == nil)
                    failure = nil
                } catch { failure = error.localizedDescription }
            }
        } message: { pipeline in
            Text(pipeline.sections.flatMap(\.steps).map { PipelineVocabulary.stepTitle($0.name) }.joined(separator: " → "))
        }
    }
}
