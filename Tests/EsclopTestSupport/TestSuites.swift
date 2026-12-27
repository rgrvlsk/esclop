// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation

/// The settings suites this test process makes. A test cannot remove its own: cfprefsd writes a
/// removed suite's file back to ~/Library/Preferences until about ten seconds after the last
/// change. So each suite is noted in $TMPDIR/esclop-test-suites/<process>, and Scripts/test.sh
/// removes the files of processes that are gone.
public enum TestSuites {
    /// A name for a throwaway suite, noted. Named as the app's own is: on CI runners a suite at a
    /// path sometimes lost a write, even to a read through the same UserDefaults, and a change
    /// through key-value observation.
    public static func name(prefix: String = "dev.esclop.tests.") -> String {
        let suite = prefix + UUID().uuidString
        note(suite)
        return suite
    }

    /// Notes a suite made under another name: an `esclop` run's, for its ESCLOP_SUPPORT_DIR.
    public static func note(_ suite: String) {
        _ = folderExists
        // Opened to append, so tests that run at once, and lines of one process, never mix.
        let descriptor = open(folder.appendingPathComponent("\(getpid())").path, O_WRONLY | O_CREAT | O_APPEND, 0o600)
        guard descriptor >= 0 else { return }
        let line = Array("\(suite)\n".utf8)
        _ = write(descriptor, line, line.count)
        close(descriptor)
    }

    private static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-test-suites", isDirectory: true)
    private static let folderExists: Void? = try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
}
