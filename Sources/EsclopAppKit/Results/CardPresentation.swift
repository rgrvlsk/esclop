// SPDX-License-Identifier: GPL-3.0-or-later
//
// What a floating result says, as plain values: the footer, the card's buttons, the detail card
// and what VoiceOver reads. Kept apart from the views so the wording and the arithmetic are
// tested without drawing. All of the result's copy lives here.

import EsclopCore
import EsclopIPC
import Foundation

public struct CardPresentation: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case saving, neutral, warm, error }

    public enum Action: Hashable, Sendable {
        case undo
        case convert(OutputFormat)
        case downscale
        case crop
        case more
        /// Opens the compare window on the result.
        case compare
        case openDetail
        case closeDetail
        case retry
        /// A file macOS keeps L'Esclop from reading: opens Files & Folders with the guide that
        /// names the switch (`ReadAccess`, `AccessGuidePanel`).
        case grantAccess
        case reveal
        case copy
        case dismiss
        /// Stops a job that is still running and removes its card.
        case stop
        /// Uploads the result to the default upload target.
        case upload
        case cancelUpload
        case retryUpload
        case copyLink
        /// Runs the file again from its original, keeping its metadata.
        case keepMetadata
        /// Saves a copied image to Downloads in one click.
        case save
        case saveAs
        /// The system's share services for the file.
        case share
        /// Moves the optimised file to the Trash and removes the card.
        case trash
        /// Opens the options on the Optimise tab: format, size, crop. The detail's "…" menu
        /// names it Convert… (docs/design/targets: pr2-detail-card).
        case convertOptions
        /// A watched-folder notice about too many files at once: optimise them after all.
        case optimiseAnyway
        /// A PDF's pages as optimised images, in a folder beside it (`esclop pdf pages`).
        case pagesAsImages
        /// An audio file's cover art as an optimised image beside it, a result of its own.
        case extractCover
        /// The offer of a copied web address of media: download it, then optimise it.
        case download

        /// The label on a button in the detail card.
        public var title: String {
            switch self {
            case .undo: return Strings.text("Undo")
            case let .convert(format): return Strings.format("Convert to %@", CardPresentation.formatName(format))
            case .downscale: return Strings.text("Downscale to half")
            case .crop: return Strings.text("Crop")
            case .more: return Strings.text("More options")
            case .compare: return Strings.text("Compare")
            case .openDetail: return Strings.text("Show details")
            case .closeDetail: return Strings.text("Hide details")
            case .retry: return Strings.text("Retry")
            case .grantAccess: return Strings.text("Grant Access…")
            case .reveal: return Strings.text("Show in Finder")
            case .copy: return Strings.text("Copy")
            case .dismiss: return Strings.text("Dismiss")
            case .stop: return Strings.text("Stop")
            case .upload: return Strings.text("Upload")
            case .cancelUpload: return Strings.text("Stop Uploading")
            case .retryUpload: return Strings.text("Upload Again")
            case .copyLink: return Strings.text("Copy Link")
            case .keepMetadata: return Strings.text("Restore")
            case .save: return Strings.text("Save")
            case .saveAs: return Strings.text("Save as…")
            case .share: return Strings.text("Share…")
            case .trash: return Strings.text("Move to Trash")
            case .convertOptions: return Strings.text("Convert…")
            case .optimiseAnyway: return Strings.text("Optimise Them Anyway")
            case .pagesAsImages: return Strings.text("Pages as Images")
            case .extractCover: return Strings.text("Extract Cover")
            case .download: return Strings.text("Download and optimise")
            }
        }

        /// The word under a round button in the detail: short, since three share a row.
        public var caption: String {
            switch self {
            case .reveal: return "Finder"
            default: return title
            }
        }

        /// The tooltip of a round hover button, and what VoiceOver says for the action.
        public var accessibilityName: String {
            switch self {
            case .undo: return Strings.text("Undo, restore the original")
            case .copy: return Strings.text("Copy the file")
            case .compare: return Strings.text("Compare the original and the optimised file")
            case .keepMetadata: return Strings.text("Restore the removed metadata")
            case .save: return Strings.text("Save to Downloads")
            default: return title

            }
        }

        public var symbol: String {
            switch self {
            case .undo: return "arrow.uturn.backward"
            case .convert, .convertOptions: return "arrow.left.arrow.right"
            case .downscale: return "arrow.down.right.and.arrow.up.left"
            case .crop: return "crop"
            case .more: return "ellipsis"
            case .compare: return "rectangle.lefthalf.inset.filled"
            case .openDetail: return "rectangle.expand.vertical"
            case .closeDetail, .dismiss, .stop: return "xmark"
            case .retry: return "arrow.clockwise"
            case .grantAccess: return "lock.open"
            case .reveal: return "folder"
            case .copy: return "square.on.square"
            case .upload, .retryUpload: return "icloud.and.arrow.up"
            case .cancelUpload: return "xmark.circle"
            case .copyLink: return "link"
            case .keepMetadata: return "arrow.uturn.backward.circle"
            case .save, .saveAs: return "square.and.arrow.down"
            case .share: return "square.and.arrow.up"
            case .trash: return "trash"
            case .optimiseAnyway: return "arrow.forward"
            case .pagesAsImages: return "photo.on.rectangle.angled"
            case .extractCover: return "photo"
            case .download: return "arrow.down"
            }
        }
    }

    /// What the capsule pinned to the thumbnail's bottom edge shows.
    public enum Capsule: Equatable, Sendable {
        case working(String)
        /// A saving: the ring, the figure, the original size and the new one.
        case result(before: Int, after: Int)
        /// No symbol: the empty ring, nothing saved ("Already optimised").
        case status(symbol: String?, text: String)
        case error(title: String, message: String)
        case notice(title: String, detail: String)
    }

    public var fileName: String
    public var capsule: Capsule
    /// The footer's first line where no saving is drawn: "Already optimised", "Optimising…".
    public var headline = ""
    /// Its second line: the file's name, the size left as it was, or why it failed.
    public var caption = ""
    public var tone: Tone
    /// Work done so far while optimising; nil when the engine cannot tell.
    public var progress: Double?
    public var isWorking: Bool
    /// The card's round buttons on hover, chosen by where the file came from (`tools(copied:undo:)`).
    public var tools: [Action]
    /// Every action, for the keyboard and VoiceOver.
    public var actions: [Action]

    // The detail card (docs/design/targets: pr2-detail-card)
    /// "2.4 MB → 612 kB", or the one size when nothing changed.
    public var change: String
    /// "PNG → WebP"
    public var formats: String
    /// "2940 × 1912", or the duration for video and audio.
    public var dimensions: String?
    /// The charcoal button: what the person most likely does next. The same choice as the card's
    /// first round button.
    public var primary: Action?
    /// Under its title: the folder the file is in, or what Copy does.
    public var primaryDetail: String?
    /// Up to two round buttons beside it.
    public var secondary: [Action]
    /// What "…" lists: everything else.
    public var menu: [Action]
    /// Convert, downscale and crop as direct actions, for VoiceOver; the menu reaches them
    /// through Convert….
    public var editing: [Action] = []
    /// What optimising took from the picture's metadata, for the "Removed" strip.
    public var removedMetadata: [MetadataKind] = []
    /// "Location, camera, date"
    public var removedSummary = ""
    /// Compare is the detail's loupe: a picture that lost detail, with its original kept.
    public var loupe = false
    /// Restore is offered for the removed metadata: its re-run makes the kept crop, scale and fit
    /// again, so it is offered after them too.
    public var restorable = false

    public var accessibilityLabel: String

    @MainActor
    public init(card: ResultCard, locale: Locale = Strings.locale) {
        func t(_ key: String) -> String { Strings.text(key, locale: locale) }
        func f(_ key: String, _ arguments: any CVarArg...) -> String { String(format: t(key), locale: locale, arguments: arguments) }
        let name = card.displayName ?? card.source.lastPathComponent
        let kind = MediaKind.of(card.source)
        fileName = name
        tone = card.aggressive ? .warm : .saving
        progress = nil
        isWorking = false
        tools = []
        change = Figures.bytes(card.bytesBefore, locale: locale)
        formats = Self.formatName(of: card.source)
        dimensions = nil
        secondary = []
        menu = []
        let editing = Self.editingActions(for: card.source, kind: kind)

        switch card.phase {
        case let .working(fraction):
            isWorking = true
            headline = card.downloading ? t("Downloading…") : card.aggressive ? t("Optimising harder…") : t("Optimising…")
            capsule = .working(headline)
            caption = name
            progress = fraction >= 0 ? min(1, fraction) : nil
            // The buttons only show while the options popover is open; "…" must stay so the
            // popover keeps its anchor while a choice from it runs.
            tools = card.machine.menuOpen ? [.more] : []
            actions = [.stop]
            // A detail left open while the file runs again stops it with its charcoal button.
            primary = .stop
            accessibilityLabel = card.downloading ? f("%@, downloading", name) : f("%@, optimising, %@", name, Figures.bytes(card.bytesBefore, locale: locale))
        case let .done(result) where card.pages != nil:
            // A PDF's pages as images: the card stands for their folder, which Show in Finder,
            // Copy, Share… and a drag give. Nothing to undo, convert or compare.
            let pages = card.pages ?? 0
            let count = pages == 1 ? t("1 page") : f("%d pages", pages)
            fileName = card.displayName ?? result.output.lastPathComponent
            capsule = .status(symbol: Action.pagesAsImages.symbol, text: f("%@ · %@", count, Figures.bytes(result.bytesAfter, locale: locale)))
            headline = count
            caption = fileName
            tone = .neutral
            change = Figures.bytes(result.bytesAfter, locale: locale)
            formats = change
            tools = [.reveal]
            primary = .reveal
            primaryDetail = FileManager.default.displayName(atPath: result.output.deletingLastPathComponent().path)
            secondary = [.copy]
            menu = [.share, .trash]
            actions = [.openDetail, .reveal, .copy, .dismiss]
            accessibilityLabel = "\(fileName), \(count)"
        case let .done(result):
            fileName = card.displayName ?? result.output.lastPathComponent
            if Figures.isNoSaving(before: result.bytesBefore, after: result.bytesAfter) {
                // Never "✓ 379 kB · −0 %": a result with no saving reads as already optimised, or
                // as what it did when it removed the metadata.
                let size = Figures.bytes(result.bytesAfter, locale: locale)
                if Self.removedMetadata(result) {
                    capsule = .status(symbol: nil, text: f("Metadata removed · %@", size))
                    headline = t("Metadata removed")
                    caption = f("%@, already as small as it gets", size)
                } else {
                    capsule = .status(symbol: nil, text: f("Already optimised · %@", size))
                    headline = t("Already optimised")
                    caption = f("%@, left as it was", size)
                }
                tone = .neutral
            } else {
                capsule = .result(before: result.bytesBefore, after: result.bytesAfter)
                caption = fileName
            }
            if result.bytesAfter > result.bytesBefore { tone = .neutral }
            let undo: [Action] = result.backup != nil ? [.undo] : []
            let resultEditing = Self.editingActions(for: result.output, kind: result.kind)
            tools = Self.tools(copied: card.actsAsCopiedImage, undo: !undo.isEmpty)
            change = Figures.change(before: result.bytesBefore, after: result.bytesAfter, locale: locale)
            formats = Self.formatName(of: result.source) == Self.formatName(of: result.output)
                ? Self.formatName(of: result.output)
                : "\(Self.formatName(of: result.source)) → \(Self.formatName(of: result.output))"
            dimensions = Self.dimensions(result)
            // Compare only when there is an original to compare with; for a picture, only when
            // optimising lost detail, and then it is the loupe.
            let comparable = result.backup != nil || result.output.standardizedFileURL != result.source.standardizedFileURL
            // Not after a crop, downscale or fit: the two files no longer line up pixel for pixel,
            // and the window compares them.
            loupe = comparable && result.kind == .image && Self.lossy(result.output) && !card.adjusted
            let compare = result.kind == .image ? loupe : comparable
            (primary, primaryDetail, secondary, menu) = Self.detail(card, undo: !undo.isEmpty, editing: resultEditing, compare: compare, trash: true, t: t)
            self.editing = resultEditing

            actions = Self.distinct([.openDetail] + tools + [.reveal, .copy, .dismiss])
            accessibilityLabel = "\(fileName), \(Self.announcement(for: result, locale: locale))"
            if RemovedMetadata.original(of: result, origin: card.origin) != nil {
                removedMetadata = card.removedMetadata
                removedSummary = Self.summary(of: card.removedMetadata, t: t)
                restorable = true
            }
        case let .unchanged(bytes, metadataKept):
            capsule = .status(symbol: nil, text: metadataKept ? t("Unchanged · metadata kept") : f("Already optimised · %@", Figures.bytes(bytes, locale: locale)))
            headline = metadataKept ? t("Metadata kept") : t("Already optimised")
            caption = metadataKept ? t("Removing it would enlarge or damage the file") : f("%@, left as it was", Figures.bytes(bytes, locale: locale))
            tone = .neutral
            tools = Self.tools(copied: card.actsAsCopiedImage, undo: false)
            change = f("Kept the original, %@", Figures.bytes(bytes, locale: locale))
            (primary, primaryDetail, secondary, menu) = Self.detail(card, undo: false, editing: editing, t: t)
            self.editing = editing
            actions = Self.distinct([.openDetail] + tools + [.reveal, .copy, .dismiss])
            accessibilityLabel = metadataKept
                ? f("%@, unchanged, metadata kept: removing it would enlarge or damage the file", name)
                : f("%@, already optimised, kept the original", name)
        case let .restored(result):
            fileName = card.displayName ?? result.source.lastPathComponent
            capsule = .status(symbol: "arrow.uturn.backward", text: f("Original restored · %@", Figures.bytes(result.bytesBefore, locale: locale)))
            headline = t("Original restored")
            // Undo never deletes: a version edited after optimising went to the Trash, and the
            // card says where, in place of the size the detail still shows.
            caption = card.editInTrash ? t("Your edited version is in the Trash") : Figures.bytes(result.bytesBefore, locale: locale)
            tone = .neutral
            let restoredEditing = Self.editingActions(for: result.source, kind: result.kind)
            tools = Self.tools(copied: card.actsAsCopiedImage, undo: false)
            change = Figures.bytes(result.bytesBefore, locale: locale)
            formats = Self.formatName(of: result.source)
            dimensions = Self.dimensions(result)
            (primary, primaryDetail, secondary, menu) = Self.detail(card, undo: false, editing: restoredEditing, t: t)
            self.editing = restoredEditing
            actions = Self.distinct([.openDetail] + tools + [.reveal, .copy, .dismiss])
            accessibilityLabel = f("%@, original restored", fileName) + (card.editInTrash ? ". " + t("Your edited version is in the Trash") : "")
        case let .failed(message):
            capsule = .error(title: t("Not optimised"), message: message)
            headline = t("Not optimised")
            caption = message
            tone = .error
            let exists = FileManager.default.fileExists(atPath: card.source.path)
            actions = exists ? (card.readAccess == nil ? [] : [.grantAccess]) + [.retry, .reveal, .dismiss] : [.dismiss]
            accessibilityLabel = f("%@, not optimised: %@ The original is kept.", name, message)
        case let .notice(title, message):
            fileName = ""
            capsule = .notice(title: title, detail: message)
            tone = .neutral
            actions = (card.noticeAction.map { [$0.action] } ?? []) + [.dismiss]
            accessibilityLabel = "\(title). \(message)"
        }
        applyUpload(card, name: fileName, t: t, f: f)
    }

    /// The upload's state over the result's: progress and Stop while it goes, the link once it is
    /// on the clipboard, the reason and Upload Again when it fails (the file stays put).
    @MainActor private mutating func applyUpload(_ card: ResultCard, name: String, t: (String) -> String, f: (String, any CVarArg...) -> String) {
        switch card.upload {
        case let .uploading(fraction):
            capsule = .working(f("Uploading… %d %%", Int((min(1, max(0, fraction)) * 100).rounded())))
            headline = f("Uploading… %d %%", Int((min(1, max(0, fraction)) * 100).rounded()))
            caption = name
            progress = min(1, max(0, fraction))
            promote(.cancelUpload)
            actions = [.cancelUpload] + actions.filter { $0 != .dismiss } + [.dismiss]
            accessibilityLabel = f("%@, uploading", name)
        case let .uploaded(_, copied):
            // Kept off the clipboard (something was copied meanwhile): ready for Copy Link.
            capsule = .status(symbol: "link", text: copied ? t("Uploaded · link copied") : t("Uploaded · link ready"))
            headline = copied ? t("Link copied") : t("Link ready")
            caption = name
            tone = .saving
            tools = [.copyLink, .more]
            promote(.copyLink)
            actions = [.copyLink] + actions
            accessibilityLabel = copied ? f("%@, uploaded, the link is on the clipboard", name) : f("%@, uploaded, the link is ready to copy", name)
        case let .failed(message):
            capsule = .error(title: t("Not uploaded"), message: message)
            headline = t("Not uploaded")
            caption = message
            tone = .error
            promote(.retryUpload)
            actions = [.retryUpload] + actions
            accessibilityLabel = f("%@, not uploaded: %@ The file is kept.", name, message)
        case nil:
            if card.result?.link != nil {
                capsule = .status(symbol: "link", text: t("Uploaded · link copied"))
                headline = t("Link copied")
                caption = name
                tools = [.copyLink, .more]
                promote(.copyLink)
                actions = [.copyLink] + actions
                // VoiceOver hears what the capsule shows, not the result under it.
                accessibilityLabel = f("%@, uploaded, the link is on the clipboard", name)
            }
        }
    }

    /// The detail's actions, 1 + 2 + "…" (docs/design/targets/README.md › Detail card). A copied
    /// screenshot goes back to the clipboard, with Save beside it (Show in Finder once saved); any
    /// other file is shown in Finder, with Copy beside it. Undo while a backup exists. "…" holds
    /// the design's short menu: Convert… (the options), Compare where there is an original,
    /// Share…, then Save as… for a copied image or Move to Trash for a file of the person's.
    @MainActor private static func detail(
        _ card: ResultCard, undo: Bool, editing: [Action], compare: Bool = false, trash: Bool = false, t: (String) -> String
    ) -> (Action?, String?, [Action], [Action]) {
        let clipboard = card.actsAsCopiedImage
        let detail = clipboard
            ? t("To the clipboard")
            : FileManager.default.displayName(atPath: card.shownFile.deletingLastPathComponent().path)
        let beside: Action = clipboard ? (card.savedCopy == nil ? .save : .reveal) : .copy
        // Trash only for an optimised file of the person's: never a copied image's temporary file,
        // and never an original left as it was or restored.
        // What a file of the person's gives beside it: a PDF's pages, an audio file's cover.
        let extras: [Action] = clipboard ? [] : (MediaKind.of(card.shownFile) == .pdf ? [.pagesAsImages] : [])
            + (card.hasCoverArt && MediaKind.of(card.shownFile) == .audio ? [.extractCover] : [])
        let menu: [Action] = [editing.isEmpty ? .more : .convertOptions] + (compare ? [.compare] : []) + extras + [.share]
            + (clipboard ? [.saveAs] : []) + (trash && !clipboard ? [.trash] : [])
        return (clipboard ? .copy : .reveal, detail, [beside] + (undo ? [.undo] : []), menu)
    }

    /// "Location, camera, date": the kinds in a sentence, the first capitalised.
    static func summary(of kinds: [MetadataKind], t: (String) -> String) -> String {
        let words = kinds.map { kind -> String in
            switch kind {
            case .location: return t("location")
            case .camera: return t("camera")
            case .date: return t("date")
            }
        }
        let text = words.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// An upload's own action takes the detail's charcoal button; the one it replaces goes first
    /// in "…".
    private mutating func promote(_ action: Action) {
        if let primary { menu.insert(primary, at: 0) }
        primary = action
        primaryDetail = nil
    }

    /// Convert, downscale and crop, where they apply to the file.
    static func editingActions(for url: URL, kind: MediaKind?) -> [Action] {
        var actions: [Action] = []
        if let target = convertTarget(for: url, kind: kind) { actions.append(.convert(target)) }
        if kind == .image || kind == .video { actions += [.downscale, .crop] }
        return actions
    }

    /// Picture formats that lose detail when L'Esclop writes them, where the loupe is offered
    /// ("Compare is a loupe … only when the loss is visible"). ponytail: a PNG counts, since the
    /// default compression quantises it; at compression 0 the loupe shows two equal pictures.
    /// Trigger: the engine reporting whether its encode was lossy, on the result.
    static func lossy(_ file: URL) -> Bool {
        ["jpg", "jpeg", "webp", "avif", "heic", "heif", "jxl", "png"].contains(file.pathExtension.lowercased())
    }

    /// Each action once, in its first place.
    static func distinct(_ actions: [Action]) -> [Action] {
        var seen = Set<Action>()
        return actions.filter { seen.insert($0).inserted }
    }

    /// The card's buttons, for what the person most likely wants next: a copied screenshot goes
    /// back to the clipboard, any other file is found in Finder. Undo while a backup exists. "…"
    /// opens the options, where convert, downscale and crop live.
    static func tools(copied: Bool, undo: Bool) -> [Action] {
        [copied ? .copy : .reveal] + (undo ? [.undo] : []) + [.more]
    }

    /// The one-click conversion: WebP for images (PNG for WebP itself), MP4 for other videos,
    /// AAC for audio. PDFs have none.
    public static func convertTarget(for url: URL, kind: MediaKind?) -> OutputFormat? {
        let ext = url.pathExtension.lowercased()
        switch kind {
        case .image: return ext == "webp" ? .png : .webp
        case .video: return ext == "mp4" ? nil : .mp4
        case .audio: return ext == "m4a" ? .mp3 : .aac
        case .pdf, nil: return nil
        }
    }

    /// "Optimised, 612 kB, 75 % smaller": said once when a result arrives.
    public static func announcement(for result: OptimisationResult, locale: Locale = Strings.locale) -> String {
        let size = Figures.bytes(result.bytesAfter, locale: locale)
        if Figures.isNoSaving(before: result.bytesBefore, after: result.bytesAfter) {
            let key = removedMetadata(result) ? "Metadata removed · %@" : "Already optimised · %@"
            return String(format: Strings.text(key, locale: locale), locale: locale, size)
        }
        let percent = Figures.percent(before: result.bytesBefore, after: result.bytesAfter, locale: locale).dropFirst()
        let key = result.bytesAfter <= result.bytesBefore ? "Optimised, %@, %@ smaller" : "Optimised, %@, %@ larger"
        return String(format: Strings.text(key, locale: locale), locale: locale, size, String(percent))
    }

    /// Whether the metadata was removed, which a result with no saving still did.
    // ponytail: reads the engine's English step line; a field on the result if a third reader needs it.
    static func removedMetadata(_ result: OptimisationResult) -> Bool {
        result.steps.contains { $0.hasPrefix("Removed metadata") || $0 == "Removed document metadata" }
    }

    static func dimensions(_ result: OptimisationResult) -> String? {
        if let duration = result.duration, result.kind == .video || result.kind == .audio { return Figures.duration(duration) }
        if let width = result.width, let height = result.height { return "\(width) × \(height)" }
        return nil
    }

    static func formatName(of url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        return OutputFormat(rawValue: ext == "jpg" ? "jpeg" : ext).map(formatName) ?? ext.uppercased()
    }

    static func formatName(_ format: OutputFormat) -> String {
        switch format {
        case .jpeg: return "JPEG"
        case .webp: return "WebP"
        case .hevc: return "HEVC"
        case .aac: return "AAC"
        case .gifVideo: return "GIF"
        default: return format.fileExtension.uppercased()
        }
    }

    /// A tool's last line without the file path it starts with: "/tmp/a.mov: Invalid data" says
    /// "Invalid data". The card already names the file, and paths are long and personal.
    static func readable(_ line: String) -> String {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~"), let range = trimmed.range(of: ": ", options: .backwards) else { return trimmed }
        return String(trimmed[range.upperBound...])
    }

    /// A readable message for an engine error: what went wrong and what to do.
    public static func message(for error: Error) -> String {
        if let refusal = error as? WebDownload.Refusal { return message(refusal: refusal) }
        switch EsclopError.wrap(error) {
        case let .toolMissing(tool):
            return Strings.format("%@ is missing. Reinstall L’Esclop or run Scripts/build-tools.sh.", tool)
        case let .unsupportedFile(file):
            return Strings.format("L’Esclop cannot optimise this kind of file (%@).", URL(fileURLWithPath: file).lastPathComponent)
        case let .fileNotFound(path):
            return Strings.format("%@ is no longer there.", URL(fileURLWithPath: path).lastPathComponent)
        case let .backupRemoved(_, days?):
            return days == 1 ? Strings.text("The original was removed after 1 day.") : Strings.format("The original was removed after %d days.", days)
        case .backupRemoved(_, nil):
            return Strings.text("The original’s backup is no longer there.")
        case let .toolFailed(tool, code, stderr):
            let line = readable(stderr.split(separator: "\n").last.map(String.init) ?? "")
            return line.isEmpty ? Strings.format("%@ stopped with code %d", tool, Int(code)) : Strings.format("%@ stopped with code %d: %@", tool, Int(code), line)

        case .cancelled:
            return Strings.text("Stopped before it finished.")
        case let .unreadable(kind):
            return Strings.text(EsclopError.unreadableMessage(kind))
        case let .leftAsIs(reason):
            return Strings.text(reason)
        case let .notPermitted(why):
            return forPeople(why)
        case let .invalidArgument(why) where why.hasPrefix(Self.noRecentResult):
            // "No recent result for /path. esclop_recent_results lists…": the tool name is for agents.
            let path = why.dropFirst(Self.noRecentResult.count).components(separatedBy: ". ").first ?? ""
            return Strings.format("There is no recent result for %@ to restore.", URL(fileURLWithPath: path).lastPathComponent)
        case .alreadySmaller:
            return Strings.text("The file is already as small as it gets.")
        case .metadataKept:
            return Strings.text("Metadata kept: removing it would enlarge or damage the file.")
        case let .cannotFit(target, smallest?):
            return Strings.format("Could not fit under %@. The smallest attempt was %@.", Figures.bytes(target), Figures.bytes(smallest))
        case let .cannotFit(target, nil):
            return Strings.format("Could not fit under %@. No attempt came out smaller than the original.", Figures.bytes(target))
        case let .losslessCannotFit(format):
            return Strings.format("%@ is lossless, so it cannot be fitted to a size.", format)
        case let .other(message):
            // A sentence the catalogue knows (BackupStore.untrashableEdit, EsclopError's
            // noWritePermission and readOnlyDisk) is translated; any
            // other stays as it is.
            return Strings.text(message)
        case let other:
            return other.description
        }
    }

    /// Why a download was refused, without the address: the card names the file.
    static func message(refusal: WebDownload.Refusal, locale: Locale = Strings.locale) -> String {
        switch refusal {
        case let .status(_, code): return Strings.format("The server answered with error %d.", code, locale: locale)
        case let .tooLarge(_, largest): return Strings.format("It is larger than %@.", Figures.bytes(largest, locale: locale), locale: locale)
        case .notMedia: return Strings.text("It is not an image, video, PDF or audio file.", locale: locale)
        case .local: return Strings.text("It is on this Mac or the local network: download it with Optimise Clipboard.", locale: locale)
        }
    }

    // ponytail: matches the engine's English (Service.restoreBackup, PDFEngine, PDFPageTools); a
    // reworded engine message shows in English again, CatalanCoverageTests names the three.
    private static let noRecentResult = "No recent result for "

    /// The engine writes these refusals for agents and logs; a card says them in the person's
    /// language. Anything not listed is looked up as it is, then shown as it is.
    // ponytail: still English on a card: refusals that carry a path (PipelineRunner's "… already
    // exists and replacing files is not allowed here", "pipelines never delete folders (…)") and
    // `.invalidArgument`, `.invalidPipeline`, `.other`. Key them when a card shows one in practice.
    private static func forPeople(_ why: String) -> String {
        if why.hasPrefix("agents may not overwrite originals") {
            return Strings.text("Agents may not replace originals. Allow it in Settings › Agents, or ask for the result somewhere else.")
        }
        if why.hasSuffix(" is password protected") {
            return Strings.format("%@ is password protected.", String(why.dropLast(" is password protected".count)))
        }
        return Strings.text(why)
    }
}
