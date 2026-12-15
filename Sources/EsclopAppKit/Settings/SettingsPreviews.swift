// SPDX-License-Identifier: GPL-3.0-or-later

import EsclopCore
import EsclopIPC
import SwiftUI

extension MediaKind {
    var sample: (name: String, bytes: Int, pixels: Int?) {
        switch self {
        case .image: ("Creus.jpg", 2_400_000, 3024)
        case .video: ("Passeig.mov", 38_000_000, 1920)
        case .pdf: ("Memòria.pdf", 11_000_000, nil)
        case .audio: ("Entrevista.wav", 8_000_000, nil)
        }
    }
}

func mediaNames(_ kinds: Set<MediaKind>) -> String {
    MediaKind.allCases.filter(kinds.contains).map { PipelineVocabulary.sectionTitle($0) }.joined(separator: ", ")
}

struct MediaPicker: View {
    @Binding var kind: MediaKind

    var body: some View {
        Picker(Strings.text("File type"), selection: $kind) {
            ForEach(MediaKind.allCases, id: \.self) { type in
                Text(PipelineVocabulary.sectionTitle(type)).tag(type)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .padding(.bottom, Spacing.xs)
    }
}

struct NavigationRow: View {
    let title: String
    let detail: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: Spacing.m) {
                IconBadge(symbol: icon, size: 32).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(Ink.text)
                        .lineLimit(1).truncationMode(.middle).help(title)
                    if !detail.isEmpty {
                        Text(detail).font(.system(size: 12)).foregroundStyle(Ink.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").foregroundStyle(Ink.secondary).accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }
}

struct DestinationPreview: View {
    let model: SettingsViewModel
    @State private var conversion = false

    var body: some View {
        let kind = model.mediaKind
        let converted = kind != .pdf && conversion
        let key = converted ? EsclopSettings.convertedBehaviour(for: kind) : EsclopSettings.optimisedBehaviour(for: kind)
        if let raw = model.value(key.key)?.stringValue, let behaviour = FileBehaviour(rawValue: raw) {
            let source = URL(fileURLWithPath: "/" + Strings.text("Examples") + "/" + kind.sample.name)
            let ext = converted ? (kind == .image ? "webp" : kind == .video ? "mp4" : "m4a") : source.pathExtension
            let template = model.value(EsclopSettings.specificFolderTemplate.key)?.stringValue ?? ""
            let name = model.value(EsclopSettings.sameFolderNameTemplate.key)?.stringValue ?? ""
            let location = behaviour.location(specificFolder: template)
            let path = location.destination(for: source, extension: ext, sameFolderTemplate: name)
            Divider()
            HStack {
                if kind != .pdf {
                    Picker(Strings.text("Example"), selection: $conversion) {
                        Text(source.lastPathComponent).tag(false)
                        Text(source.lastPathComponent + " → " + ext.uppercased()).tag(true)
                    }
                    .labelsHidden().fixedSize()
                } else {
                    Text(source.lastPathComponent)
                }
                Image(systemName: "arrow.right").foregroundStyle(Ink.secondary).accessibilityHidden(true)
                Text(behaviour == .temporary ? Strings.text("Temporary folder") + "/" + path.lastPathComponent : PathInput.abbreviate(path))
                    .textSelection(.enabled).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            if behaviour == .inPlace {
                PanelFooter(text: Strings.text("The original is kept in Originals."))
            }
        }
    }
}
