// SPDX-License-Identifier: GPL-3.0-or-later
//
// Which switch would let L'Esclop read a file macOS keeps it from. System Settings › Privacy &
// Security › Files & Folders lists L'Esclop with one switch per folder (Desktop, Documents,
// Downloads), kind of volume, and other app whose data it tried to read (Telegram); the first
// refused read adds the switch, turned off. A failed card's Grant Access… opens that page with
// `AccessGuidePanel`, which names the switch.

import AppKit
import EsclopCore
import Foundation

public enum ReadAccess: Equatable, Sendable {
    case desktop, documents, downloads, removableVolumes, networkVolumes
    /// Files another app keeps in its container, under that app's name.
    case appData(appName: String, bundleID: String)

    /// The switch's label, in System Settings' own words.
    public var switchName: String {
        switch self {
        case .desktop: return Strings.text("Desktop")
        case .documents: return Strings.text("Documents")
        case .downloads: return Strings.text("Downloads")
        case .removableVolumes: return Strings.text("Removable Volumes")
        case .networkVolumes: return Strings.text("Network Volumes")
        case let .appData(name, _): return name
        }
    }

    /// The switch for `file`, or nil when none would help: its own permissions keep everyone but
    /// its owner out, or it lies where Files & Folders has no switch. Call it only for a file
    /// L'Esclop could not read.
    public static func needed(
        for file: URL,
        home: URL = FileManager.default.homeDirectoryForCurrentUser,
        appName: (String) -> String? = ReadAccess.appName(bundleID:)
    ) -> ReadAccess? {
        guard openToUser(file) else { return nil }
        let path = file.standardizedFileURL.path
        func inside(_ folder: URL) -> String? {
            let root = folder.standardizedFileURL.path + "/"
            return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : nil
        }
        if let rest = inside(Paths.appContainers(in: home)), let bundleID = rest.split(separator: "/").first.map(String.init) {
            return .appData(appName: appName(bundleID) ?? bundleID, bundleID: bundleID)
        }
        if inside(home.appendingPathComponent("Desktop")) != nil { return .desktop }
        if inside(home.appendingPathComponent("Documents")) != nil { return .documents }
        if inside(home.appendingPathComponent("Downloads")) != nil { return .downloads }
        if inside(URL(fileURLWithPath: "/Volumes")) != nil {
            let values = try? file.resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey])
            if values?.volumeIsLocal == false { return .networkVolumes }
            if values?.volumeIsRemovable == true || values?.volumeIsEjectable == true { return .removableVolumes }
        }
        return nil
    }

    /// Whether the file's own permissions let this user read it, so that only macOS stands in the
    /// way. A file another user keeps to themselves stays unreadable whatever the switches say.
    // ponytail: owner and other bits only. A file readable only through its group or an ACL gets
    // the plain permission message without Grant Access…; check group membership and ACLs if one
    // is reported.
    static func openToUser(_ file: URL) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue
        else { return false }
        let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value
        return (owner == getuid() && mode & 0o400 != 0) || mode & 0o004 != 0
    }

    /// The name Files & Folders shows for the app with `bundleID`.
    public static func appName(bundleID: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), let bundle = Bundle(url: url) else { return nil }
        return (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") ?? bundle.object(forInfoDictionaryKey: "CFBundleName")) as? String
    }
}
