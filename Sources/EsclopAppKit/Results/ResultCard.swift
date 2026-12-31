// SPDX-License-Identifier: GPL-3.0-or-later
//
// One floating result: a file being optimised, then what came of it. The app model owns the
// cards; the floating stack draws them.

import AppKit
import EsclopCore
import Foundation
import Observation

@MainActor @Observable
public final class ResultCard: Identifiable {
    public enum Phase {
        /// `fraction` is 0...1; the engine reports -1 when it cannot tell.
        case working(fraction: Double)
        case done(OptimisationResult)
        /// The optimiser found nothing smaller; the file was left as it was. `metadataKept`: its
        /// metadata too, since removing it would have made the file larger.
        case unchanged(bytes: Int, metadataKept: Bool = false)
        /// The backup went back in place of the result.
        case restored(OptimisationResult)
        case failed(String)
        /// A short message with no file (the pause hotkey's states).
        case notice(title: String, detail: String)
    }

    public let id = UUID()
    public let jobID: UUID
    public let source: URL
    public let origin: RequestOrigin
    public let aggressive: Bool
    /// The source size when the job started, so the working card can show it.
    public let bytesBefore: Int
    public var phase: Phase
    /// Shown instead of the file name, for files the person never named ("Copied image").
    public var displayName: String?
    /// The picture of the current file, at its own aspect ratio.
    public var thumbnail: NSImage?
    /// The original's picture, for the crop editor in the options.
    public var originalThumbnail: NSImage?
    /// Level, hover and auto-hide (DESIGN.md › Floating result).
    public var machine: FloatingResultMachine
    /// How long the job should take; over two seconds the card shows the time left.
    public var expectedDuration: TimeInterval
    /// When the work started, for the time left.
    public var startedAt = Date()
    /// Where the file came from and the format it arrived in (DESIGN.md › Origin rules).
    public var fileOrigin: FileOrigin?
    public var inputType: String?
    /// How the current result was made: the default, a suggestion, a rule or a popover choice.
    public var choice: OptimiseChoice = .standard
    /// The clipboard rule that chose `choice`, shown as a glyph on the capsule.
    public var appliedRule: ClipboardRule?
    /// Which tab the options popover opens on (Crop opens Size).
    public var optionsTab: OptionsTab = .optimise
    /// Where Save put a copy of a copied image; Show in Finder shows it from then on.
    public var savedCopy: URL?
    /// The switch in Files & Folders that would let L'Esclop read the file, when it failed for
    /// want of it (`ReadAccess.needed`).
    public var readAccess: ReadAccess?
    /// What optimising took from the picture's metadata, worked out when the detail opens
    /// (`RemovedMetadata`). Empty until then, and for anything but a picture.
    public var removedMetadata: [MetadataKind] = []
    /// The last run cropped, downscaled or fitted the file: the result no longer lines up with
    /// its original pixel for pixel (no loupe), and Original is not the size it has.
    public var adjusted = false
    /// The scale the last run applied to the original, 1 when it was not scaled (a crop is not a
    /// scale): the Size tab's chosen tile. Every re-run applies it again, until Original.
    public var downscale = 1.0
    /// The crop the last run applied to the original; every re-run applies it again, until
    /// Original or Reset.
    /// ponytail: the crop and the scale live as long as the card; a card made again (from Recent
    /// after it hid, or by Retry) runs uncropped. Trigger: the results log recording them.
    public var crop: CropSize?
    /// The Fit target the last run applied, in bytes; every re-run fits again, until Original.
    public var fit: Int?
    /// Undo or a re-run is putting the original back; Undo and another re-run wait until it is
    /// done.
    public var restoring = false
    /// Undo moved a version edited after optimising to the Trash: the restored card says so.
    public var editInTrash = false
    /// The original as L'Esclop last knew it: put back by a restore, or left unchanged.
    @ObservationIgnored var sourceVersion: FileVersion?
    /// Its job's `staysHere`, for the runs that start from the card.
    @ObservationIgnored var staysHere: Bool?
    /// The detail's name is being edited: the card's keys stand aside, and come back after.
    public var renaming = false
    /// The "Go to the newest result" hotkey asked for this card to take the keys; the card
    /// takes them once and clears it.
    public var wantsFocus = false
    /// The card has the keys the hotkey lent it: Esc, or Undo, Copy or Save, gives them back to
    /// the app in front.
    public var lentKeys = false
    /// An audio file whose original carries cover art: "…" offers Extract Cover.
    public var hasCoverArt = false
    /// A PDF's pages saved as images: the card stands for their folder, with this many pages.
    public var pages: Int?
    /// The detail's picture is a loupe (Compare); nil when it is not.
    public var loupe: LoupeState?
    /// The row of the detail's "…" menu under the pointer or the arrow keys.
    public var menuHighlight: Int?
    /// The result's upload, from the Share tab or an automatic upload; nil when there is none.
    public var upload: UploadState?
    /// The target the last upload went to, for "Upload again".
    var uploadTarget: String?
    var uploadTask: Task<Void, Never>?
    @ObservationIgnored var uploadTurn: UUID?
    /// Runs the job again after an error.
    var retry: (() -> Void)?
    /// A notice's one action and what it runs: a watched folder's "Optimise Them Anyway", a
    /// copied address's "Download and optimise".
    var noticeAction: (action: CardPresentation.Action, run: () -> Void)?
    /// The work is a download: the card says "Downloading…" until the file arrives.
    public var downloading = false

    /// Shows a download's share received, from any thread; a late report never moves it back.
    nonisolated var downloadProgress: @Sendable (Double) -> Void {
        { [weak self] fraction in
            Task { @MainActor in
                guard let self, case let .working(shown) = self.phase, fraction > shown else { return }
                self.phase = .working(fraction: fraction)
            }
        }
    }
    var cancelWork: (() -> Void)?
    var timer: Task<Void, Never>?

    /// A copied image, or a file shown from L'Esclop's temporary folder (a promised or downloaded
    /// drop optimised in place, or the temporary output location), which macOS clears: its
    /// actions are a copied image's (Copy, Save to Downloads, Save as…), never Show in Finder or
    /// Move to Trash on a folder that goes away.
    var actsAsCopiedImage: Bool {
        origin == .clipboard || shownFile.standardizedFileURL.path.hasPrefix(Paths.temporary.standardizedFileURL.path + "/")
    }

    /// The two files the loupe shows, while both are there.
    var loupeSides: (before: URL, after: URL)? {
        guard case let .done(result) = phase, case let .ready(before, after) = CompareSides.resolve(result, restored: false) else { return nil }
        return (before, after)
    }

    public init(
        jobID: UUID, source: URL, origin: RequestOrigin, aggressive: Bool = false,
        bytesBefore: Int, phase: Phase = .working(fraction: 0)
    ) {
        self.jobID = jobID
        self.source = source
        self.origin = origin
        self.aggressive = aggressive
        self.bytesBefore = bytesBefore
        self.phase = phase
        let expected = JobEstimate.expectedSeconds(kind: MediaKind.of(source), bytes: bytesBefore, aggressive: aggressive)
        expectedDuration = expected
        var machine = FloatingResultMachine()
        switch phase {
        case .working: break
        case .failed: machine.failed(at: Date(), hideAfter: nil)
        case .notice: machine.notice(at: Date(), hideAfter: 3)
        default: machine.finished(at: Date(), hideAfter: nil)
        }
        self.machine = machine
    }

    public enum UploadState: Equatable, Sendable {
        case uploading(fraction: Double)
        /// `copied`: the link went on the clipboard. An automatic upload's stays off it when
        /// something was copied after the job started.
        case uploaded(URL, copied: Bool = true)
        /// The file stays where it is; the message says why the upload did not go through.
        case failed(String)
    }

    /// The link to copy: this card's upload, or a result that was an upload (`esclop upload`).
    public var link: URL? {
        if case let .uploaded(link, _) = upload { return link }
        return result?.link
    }

    public var result: OptimisationResult? {
        if case let .done(result) = phase { return result }
        return nil
    }

    public var isWorking: Bool {
        if case .working = phase { return true }
        return false
    }

    /// What did not happen: the file was not optimised, or the optimised file was not uploaded.
    public enum Failure: Equatable, Sendable {
        case optimise
        case upload
    }

    public var failure: Failure? {
        if case .failed = phase { return .optimise }
        if case .failed = upload { return .upload }
        return nil
    }

    /// Why it failed, in the failure's own words.
    public var failureMessage: String? {
        if case let .failed(message) = phase { return message }
        if case let .failed(message) = upload { return message }
        return nil
    }

    public var presentation: CardPresentation {
        CardPresentation(card: self)
    }

    /// The file the card stands for: the optimised output, the original once restored, else the
    /// source. Show in Finder and Copy use it.
    public var shownFile: URL {
        switch phase {
        case let .done(result): return result.output
        case let .restored(result): return result.source
        default: return source
        }
    }

    /// The file the thumbnail can be dragged out as, or nil while there is nothing finished to give.
    public var draggableFile: URL? {
        switch phase {
        case .done, .unchanged, .restored: return shownFile
        default: return nil
        }
    }
}

extension ResultCard: ShowsUpload {}
