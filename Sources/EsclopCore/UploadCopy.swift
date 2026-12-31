// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The file an upload sends, as it was when the upload was asked for. An upload can wait a long
/// time for its turn, and by then the file's path may hold another one: the original put back by
/// Restore, with the place and camera the result left out.
package struct UploadCopy: Sendable {
    package static var folder: URL { Paths.temporary.appendingPathComponent("uploads", isDirectory: true) }
    /// Copies given to another app, which may still read them after L'Esclop quits.
    package static var handedOver: URL { Paths.temporary.appendingPathComponent("handed-over", isDirectory: true) }

    /// In a folder of its own, under the file's name.
    package let file: URL
    /// Where the file was: the link's name comes from it.
    package let original: URL
    /// The copy as it was made.
    package private(set) var version: FileVersion = .never

    /// ponytail: a clone on the startup disk; from another volume it takes the file's time and
    /// space. Clone inside that volume if large videos on external disks make uploads wait.
    /// `version` is what the file held when the upload was asked for: another one is not
    /// sent, nor any where there was none (nil).
    package static func copy(of file: URL, version: FileVersion?, in folder: URL = folder) throws -> UploadCopy {
        var copy = UploadCopy(file: folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(file.lastPathComponent), original: file)
        do {
            // A folder that took the file's name since is not the file.
            var isDirectory: ObjCBool = false
            guard let version, FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory), !isDirectory.boolValue else { throw EsclopError.fileNotFound(file.path) }
            try version.checkStillThere(file)
            try Paths.ensure(copy.file.deletingLastPathComponent())
            try FileManager.default.copyItem(at: file.resolvingSymlinksInPath(), to: copy.file)
            // Afterwards too, so that it holds for the whole of the copy.
            try version.checkStillThere(file)
            copy.version = .asked(copy.file)
            // Stopped while a large file was copied: nobody gets it.
            if Task.isCancelled { throw EsclopError.cancelled }
            return copy
        } catch {
            copy.remove()
            throw error
        }
    }

    /// The file, for whoever sends it now: only while it is still the copy that was made.
    package func checked() throws -> URL {
        try version.checkStillThere(file)
        return file
    }

    package func remove() { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

    /// Copies an app that quit during an upload left behind.
    package static func removeLeftovers() { try? FileManager.default.removeItem(at: folder) }
}
