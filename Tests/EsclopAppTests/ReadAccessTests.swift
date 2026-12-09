// SPDX-License-Identifier: GPL-3.0-or-later

import EsclopCore
@testable import EsclopAppKit
import Foundation
import Testing

/// A file macOS keeps L'Esclop from reading names the switch in Files & Folders that lets it in,
/// in System Settings’ own words, and its card leads with “Grant Access…”.
@MainActor
@Suite struct ReadAccessTests {
    func file(_ relative: String, in home: URL, mode: Int = 0o644) throws -> URL {
        let url = home.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
        return url
    }

    @Test func theSwitchFollowsWhereTheFileIs() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-access-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let names = ["ru.keepcoder.Telegram": "Telegram"]
        func needed(_ url: URL) -> ReadAccess? { ReadAccess.needed(for: url, home: home) { names[$0] } }

        #expect(needed(try file("Library/Containers/ru.keepcoder.Telegram/Data/tmp/photo.jpg", in: home)) == .appData(appName: "Telegram", bundleID: "ru.keepcoder.Telegram"))
        #expect(needed(try file("Library/Containers/com.example.gone/Data/a.png", in: home)) == .appData(appName: "com.example.gone", bundleID: "com.example.gone"), "an app no longer installed goes by its bundle id")
        #expect(needed(try file("Desktop/shots/a.png", in: home)) == .desktop)
        #expect(needed(try file("Documents/a.png", in: home)) == .documents)
        #expect(needed(try file("Downloads/a.png", in: home)) == .downloads)
        #expect(needed(try file("Pictures/a.png", in: home)) == nil, "no switch for it")
        #expect(needed(try file("Desktop/private.png", in: home, mode: 0o000)) == nil, "its own permissions keep L'Esclop out whatever the switches say")

        #expect(ReadAccess.desktop.switchName == "Desktop")
        let ca = Locale(identifier: "ca")
        #expect(Strings.text("Downloads", locale: ca) == "Descàrregues", "as System Settings says it in Catalan")
        #expect(Strings.text("Grant Access…", locale: ca) == "Dona accés…")
    }

    @Test func theCardLeadsWithGrantAccess() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("esclop-access-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: home) }
        let source = try file("Desktop/a.png", in: home)
        let card = ResultCard(jobID: UUID(), source: source, origin: .clipboard, bytesBefore: 1000)
        card.phase = .failed(CardPresentation.message(for: EsclopError.notPermitted(EsclopError.noReadPermission)))
        #expect(card.presentation.actions.first == .retry, "without a switch, Retry stays first")
        card.readAccess = .desktop
        #expect(card.presentation.actions == [.grantAccess, .retry, .reveal, .dismiss])
    }
}
