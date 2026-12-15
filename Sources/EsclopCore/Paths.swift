// SPDX-License-Identifier: GPL-3.0-or-later
//
// Where esclop keeps things on disk. Every module uses these instead of building paths itself,
// so the CLI, the MCP server and the app agree.

import CryptoKit
import Foundation

public enum Paths {
    public static let bundleIdentifier = "dev.esclop.app"
    public static let defaultsSuite = "dev.esclop.app"

    /// Where the settings live: the app's suite, or, when `$ESCLOP_SUPPORT_DIR` is set, a suite of
    /// that folder's own (`dev.esclop.support.<hash of the folder>`), so a scripted or test run
    /// never changes the person's settings. A named suite, not a plist in the folder: a suite at
    /// a path lost writes on CI runners, even to a read through the same UserDefaults. The folder
    /// is hashed as spelled (symlinks resolve only once it exists, which would change the suite).
    /// ponytail: the suite outlives the folder, so a folder made again at the same path gets the
    /// earlier settings back, and its plist stays in ~/Library/Preferences. Give `esclop settings`
    /// a way to reset all of them if scripts that reuse a path ever need a clean start.
    public static func defaultsSuite(environment: [String: String]) -> String {
        guard let support = environment["ESCLOP_SUPPORT_DIR"], !support.isEmpty else { return defaultsSuite }
        let folder = applicationSupport(environment: environment).standardized.path
        let hash = SHA256.hash(data: Data(folder.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "dev.esclop.support.\(hash)"
    }

    /// `~/Library/Application Support/esclop`, or `$ESCLOP_SUPPORT_DIR` when it is set (tests and
    /// scripted runs keep backups, pipelines, logs and results out of the person's folder).
    public static var applicationSupport: URL { applicationSupport(environment: ProcessInfo.processInfo.environment) }

    public static func applicationSupport(environment: [String: String]) -> URL {
        if let support = environment["ESCLOP_SUPPORT_DIR"], !support.isEmpty {
            return URL(fileURLWithPath: (support as NSString).expandingTildeInPath, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("esclop", isDirectory: true)
    }

    public static var backups: URL { applicationSupport.appendingPathComponent("backups", isDirectory: true) }
    public static var pipelines: URL { applicationSupport.appendingPathComponent("pipelines", isDirectory: true) }
    public static var logs: URL { applicationSupport.appendingPathComponent("logs", isDirectory: true) }
    public static var temporary: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("esclop", isDirectory: true)
    }

    /// Where macOS keeps sandboxed apps' files, one folder per app named by its bundle id. It does
    /// not let other apps read them until the person allows it in System Settings › Privacy &
    /// Security › Files & Folders, under the reading app, per app ("Telegram").
    /// ponytail: app containers only; add ~/Library/Group Containers if an app copies from there.
    public static func appContainers(in home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent("Library/Containers", isDirectory: true)
    }

    /// Creates the folder if needed and returns it.
    @discardableResult
    public static func ensure(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

/// Placeholder engine used before EsclopOptimisers is wired in, and in tests that only need the
/// shape. Every operation fails with `toolMissing("engine")`.
public struct UnavailableEngine: OptimisationEngine {
    public init() {}

    public func optimise(_ source: URL, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { throw EsclopError.toolMissing("engine") }
    public func convert(_ source: URL, to format: OutputFormat, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { throw EsclopError.toolMissing("engine") }
    public func downscale(_ source: URL, factor: Double, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { throw EsclopError.toolMissing("engine") }
    public func crop(_ source: URL, to size: CropSize, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { throw EsclopError.toolMissing("engine") }
    public func fit(_ source: URL, underBytes: Int, request: OptimisationRequest, progress: @Sendable (OptimisationProgress) -> Void) async throws -> OptimisationResult { throw EsclopError.toolMissing("engine") }
    public func stripMetadata(_ source: URL, request: OptimisationRequest) async throws -> OptimisationResult { throw EsclopError.toolMissing("engine") }
    public func supports(_ url: URL) -> Bool { false }
}
