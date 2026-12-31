// SPDX-License-Identifier: GPL-3.0-or-later
//
// What someone dropped or opened, as it was then: work on it starts a moment later, after a
// folder question or a download, and must not take what a path leads to by that time.

import EsclopCore
import EsclopIPC
import EsclopPipelines
import Foundation

struct ChosenFiles {
    private struct Item {
        /// A link is the file it leads to at the choice, wherever it leads later.
        let url: URL
        let version: FileVersion
        /// Set for a folder: only what was one then is searched for files.
        let folder: Folder?

        init(_ url: URL) {
            self.url = PathInput.resolvingLink(url)
            version = .asked(self.url)
            folder = Folder(self.url)
        }
    }

    /// The folder at a path. Its date does not count: files come and go in it.
    private struct Folder: Equatable {
        let path: String
        let identity: FileIdentity?

        init?(_ url: URL) {
            // A new URL: one that is kept remembers what it was once told.
            let url = URL(fileURLWithPath: url.path)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            path = url.resolvingSymlinksInPath().path
            // Some servers number their files anew each time they are asked.
            let isLocal = (try? url.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal == true
            identity = isLocal ? FileIdentity(url) : nil
        }
    }

    private var items: [Item] = []

    init(_ urls: [URL] = []) { items = urls.map(Item.init) }

    var urls: [URL] { items.map(\.url) }
    var isEmpty: Bool { items.isEmpty }

    mutating func add(_ others: ChosenFiles) { items += others.items }

    /// These files: the ones chosen here as they were then, others (a download that arrived) as
    /// they are now.
    func covering(_ files: [URL]) -> ChosenFiles {
        let known = Dictionary(items.map { ($0.url.path, $0) }) { first, _ in first }
        var covered = ChosenFiles()
        covered.items = files.map { known[$0.path] ?? Item($0) }
        return covered
    }

    /// The media files chosen, and those in the folders chosen, with their versions
    /// (`PathInput.versions`): a folder's files count from now.
    func media() -> (files: [URL], versions: [String: FileVersion]) {
        var files: [URL] = []
        var versions = Dictionary(items.map { ($0.url.path, $0.version) }) { first, _ in first }
        for item in items {
            guard let folder = item.folder else {
                files.append(item.url)
                continue
            }
            guard Folder(item.url) == folder else { continue }
            let found = PathInput.expand([item.url], recursive: true)
            let listed = PathInput.versions(of: found)
            // Afterwards too, so that it holds for the whole of the list.
            guard Folder(item.url) == folder else { continue }
            files += found
            versions.merge(listed) { first, _ in first }
        }
        return (files.filter { MediaKind.of($0) != nil }, versions)
    }
}

/// Files opened before the app is ready for them, each with the drop zone's pipelines of that moment.
struct OpenedEarly {
    private(set) var drops: [(files: ChosenFiles, pipelines: [Pipeline])] = []

    mutating func add(_ files: ChosenFiles, pipelines: [Pipeline]) {
        // The same pipelines: one drop, with one question and one batch.
        if drops.last?.pipelines == pipelines { drops[drops.count - 1].files.add(files) } else { drops.append((files, pipelines)) }
    }
}
