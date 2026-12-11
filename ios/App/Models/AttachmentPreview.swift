import Foundation
import ImageIO
import UniformTypeIdentifiers

/// How a composer shows one attachment.
///
/// The rules are small and honest.  An image the platform can decode gets
/// a thumbnail.  A file that is not an image gets a document mark, never a
/// broken picture.  An image whose bytes cannot be decoded says so instead
/// of showing an empty frame.  An attachment with nothing in it shows
/// nothing at all.
///
/// The mapping is a pure function of the attachment, so a test can assert
/// what a composer draws without a device, a network or a chat turn.
public enum AttachmentPreview: Equatable, Sendable {
    /// The attachment carries an image the platform can draw.
    case thumbnail
    /// The attachment is a file that is not an image.
    case document
    /// The attachment says it is an image, but its bytes cannot be decoded,
    /// so there is no picture to show.
    case unavailable
    /// There is no attachment, or it carries no data at all.
    case empty

    /// The presentation for an attachment.
    ///
    /// The declared type decides which mark to draw, and the bytes decide
    /// whether the picture can be drawn at all: an image whose payload is
    /// not a picture says the preview is unavailable rather than pretending
    /// to show one.
    public static func presentation(for attachment: ChatAttachment?) -> AttachmentPreview {
        guard let attachment, !attachment.data.isEmpty else { return .empty }
        guard attachment.mimeType.lowercased().hasPrefix("image/") else { return .document }
        return canDecodeImage(attachment) ? .thumbnail : .unavailable
    }

    /// The symbol that stands for the presentation, or nil when there is
    /// nothing to show at all.
    public var symbolName: String? {
        switch self {
        case .thumbnail: return "photo"
        case .document: return "doc"
        case .unavailable: return "exclamationmark.triangle"
        case .empty: return nil
        }
    }

    /// What the composer says about the preview, when there is something to
    /// say.  A preview that cannot be made says so.
    public var note: String? {
        switch self {
        case .unavailable: return "Preview unavailable"
        case .thumbnail, .document, .empty: return nil
        }
    }

    /// The size of an attachment's payload in bytes, or nil when the
    /// payload is not readable base64 and the size cannot be known.
    public static func byteCount(of attachment: ChatAttachment) -> Int? {
        Data(base64Encoded: attachment.data)?.count
    }

    /// The size a composer shows next to the name.
    public static func sizeLabel(for attachment: ChatAttachment) -> String {
        guard let bytes = byteCount(of: attachment) else { return unknownSize }
        return humanSize(bytes: bytes)
    }

    /// What a composer says when the payload cannot be read at all.
    public static let unknownSize = "Size unknown"

    /// A size a person can read: "0 B", "512 B", "1 KB", "1.5 MB", "1 GB".
    ///
    /// The units are the ones people mean by them: a kilobyte is 1024
    /// bytes.  A fraction keeps one decimal place, so a size never claims
    /// more precision than it has, and a size that rounds up into the next
    /// unit reads in that unit: one megabyte less one byte reads as
    /// "1 MB", not as "1024 KB".
    public static func humanSize(bytes: Int) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(max(0, bytes))
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        // Tenths of the unit, so the fraction is exact and no locale or
        // formatter can turn "1.5" into something else.
        var tenths = Int((value * 10).rounded())
        while tenths >= 10240, unit < units.count - 1 {
            tenths = Int((Double(tenths) / 1024).rounded())
            unit += 1
        }
        let whole = tenths / 10
        let fraction = tenths % 10
        if fraction == 0 {
            return "\(whole) \(units[unit])"
        }
        return "\(whole).\(fraction) \(units[unit])"
    }

    /// The directory the previewable copies of attachments live in.
    public static let previewDirectoryName = "clutch-attachments"

    /// The directory the phone preview copies live in, inside the preview
    /// directory.
    ///
    /// The Mac app opens an attachment with Quick Look and keeps that file
    /// open while it is on screen, so the phone's own preview files live in
    /// a directory of their own:  a phone preview that sweeps up after an
    /// interrupted exit can never take the file a Mac preview is showing.
    public static let phonePreviewDirectoryName = "phone-preview"

    /// The directory the previewable copies of attachments live in.
    public static var previewDirectoryURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(previewDirectoryName, isDirectory: true)
    }

    /// The directory the phone preview copies of attachments live in.
    public static var phonePreviewDirectoryURL: URL {
        previewDirectoryURL.appendingPathComponent(phonePreviewDirectoryName, isDirectory: true)
    }

    /// The name of the temporary file an attachment's bytes are written to.
    ///
    /// The attachment id is text the host sent, so it never reaches the
    /// path.  The name is a fresh UUID with an extension taken from the
    /// media type, so a write can only ever land inside the preview
    /// directory, and two attachments never share a file.
    public static func temporaryFileName(for attachment: ChatAttachment) -> String {
        "\(UUID().uuidString).\(safeExtension(for: attachment.mimeType))"
    }

    /// The file an attachment's bytes are written to.
    public static func temporaryFileURL(for attachment: ChatAttachment) -> URL {
        previewDirectoryURL.appendingPathComponent(temporaryFileName(for: attachment))
    }

    /// The extension a temporary file carries.
    ///
    /// It comes from the media type, and only letters and digits survive,
    /// so the extension can never hold a separator or a dot-dot.
    static func safeExtension(for mimeType: String) -> String {
        let preferred = UTType(mimeType: mimeType)?.preferredFilenameExtension ?? ""
        let allowed = CharacterSet.alphanumerics
        let cleaned = String(preferred.unicodeScalars.filter { allowed.contains($0) })
        return cleaned.isEmpty ? "bin" : cleaned
    }

    /// Decoded answers by attachment id, so a composer that redraws does
    /// not read the payload again.
    private static let decodableCache = NSCache<NSString, NSNumber>()

    /// Whether the platform can read the payload as an image.
    private static func canDecodeImage(_ attachment: ChatAttachment) -> Bool {
        let key = attachment.id as NSString
        if let cached = decodableCache.object(forKey: key) {
            return cached.boolValue
        }
        let decodes = decodeImageData(attachment.data)
        decodableCache.setObject(NSNumber(value: decodes), forKey: key)
        return decodes
    }

    /// Whether the bytes are an image the platform can read.
    private static func decodeImageData(_ base64: String) -> Bool {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }
}

/// The document a preview is showing, and the page of it on screen.
///
/// The sheet draws one page at a time, and this says which one:  the
/// number of pages the file holds, and the page on screen, counted from
/// one so the owner reads it the way a book does.
///
/// A page past the end of the document lands on the last page, and a
/// page before the first lands on the first, so a move that has nowhere
/// to go never shows an empty frame.
public struct AttachmentPreviewDocument: Equatable, Sendable {
    /// How many pages the file holds.
    public let pageCount: Int
    /// The page on screen, counted from one.
    public let page: Int

    public init(pageCount: Int, page: Int) {
        self.pageCount = max(pageCount, 1)
        self.page = min(max(page, 1), self.pageCount)
    }

    /// Whether there is a page before this one.
    public var canGoBack: Bool { page > 1 }

    /// Whether there is a page after this one.
    public var canGoForward: Bool { page < pageCount }

    /// Whether the file holds more than one page.
    public var hasPages: Bool { pageCount > 1 }

    /// What the sheet shows on screen: "3 of 12".
    public var indicator: String { "\(page) of \(pageCount)" }

    /// What a screen reader is told: "Page 3 of 12".
    public var label: String { "Page \(page) of \(pageCount)" }

    /// The document with the page on screen moved to another page.
    public func moving(to page: Int) -> AttachmentPreviewDocument {
        AttachmentPreviewDocument(pageCount: pageCount, page: page)
    }

    /// The document with the page on screen moved to the page before.
    public func movingBack() -> AttachmentPreviewDocument {
        moving(to: page - 1)
    }

    /// The document with the page on screen moved to the page after.
    public func movingForward() -> AttachmentPreviewDocument {
        moving(to: page + 1)
    }
}

/// A local copy of one attachment, written so it can be opened.
///
/// The bytes travel base64 inside the chat request, so opening an
/// attachment means writing them to a file the app owns.  The name is a
/// fresh UUID inside the app's own preview directory, so nothing the host
/// sent can point the write somewhere else and two attachments never share
/// a file.
public struct AttachmentPreviewFile: Identifiable, Equatable {
    /// The id of the attachment the file holds.
    public let id: String
    /// The file the bytes were written to.
    public let url: URL
    /// The name the owner gave the attachment.
    public let title: String

    public init(id: String, url: URL, title: String) {
        self.id = id
        self.url = url
        self.title = title
    }
}

extension AttachmentPreview {
    /// Writes an attachment's bytes to a file the app owns, or nil when
    /// they cannot be read or written.
    ///
    /// The file name is a UUID inside the preview directory, so the write
    /// can only land there.
    public static func writePreviewFile(for attachment: ChatAttachment) -> AttachmentPreviewFile? {
        guard let data = Data(base64Encoded: attachment.data) else { return nil }
        let directory = phonePreviewDirectoryURL
        let url = directory.appendingPathComponent(temporaryFileName(for: attachment))
        guard url.deletingLastPathComponent().path == directory.path else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return AttachmentPreviewFile(id: attachment.id, url: url, title: attachment.displayName)
    }

    /// Whether a file is one the app wrote for a preview.
    ///
    /// The file has to sit in the preview directory and carry the app's own
    /// name shape: a UUID and an extension of letters and digits.  A file
    /// that fails either test is not the app's, and the app never removes
    /// it.
    public static func isOwnedPreviewFile(at url: URL) -> Bool {
        guard url.deletingLastPathComponent().path == phonePreviewDirectoryURL.path else { return false }
        let name = url.lastPathComponent
        guard let dot = name.lastIndex(of: ".") else { return false }
        let stem = String(name[name.startIndex..<dot])
        let ext = String(name[name.index(after: dot)...])
        guard !ext.isEmpty, ext.allSatisfy({ $0.isLetter || $0.isNumber }) else { return false }
        return UUID(uuidString: stem) != nil
    }

    /// Removes a preview file, and only a file the app owns.
    ///
    /// A file that is not the app's is left exactly where it is.
    @discardableResult
    public static func removePreviewFile(at url: URL) -> Bool {
        guard isOwnedPreviewFile(at: url) else { return false }
        do {
            try FileManager.default.removeItem(at: url)
            return true
        } catch {
            return false
        }
    }

    /// Removes the preview files an interrupted exit left behind, and says
    /// how many went.
    ///
    /// Only files the app owns are removed:  every other file in the
    /// preview directory stays exactly where it is.
    @discardableResult
    public static func removeStalePreviewFiles() -> Int {
        let directory = phonePreviewDirectoryURL
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names {
            let url = directory.appendingPathComponent(name)
            if isOwnedPreviewFile(at: url), removePreviewFile(at: url) { removed += 1 }
        }
        return removed
    }
}

/// The one-shot guard for the stale-file sweep.
///
/// A composer is made for every thread, and a second composer can
/// appear while the first one is still showing a preview.  The sweep
/// therefore runs once per process:  the files an interrupted exit left
/// behind go when the first composer of the run appears, and a file a
/// live session is holding is never taken away.
enum AttachmentPreviewSweep {
    /// The lock that guards the flag, so two composers that appear at
    /// the same moment cannot both sweep.
    private static let lock = NSLock()
    /// Whether the sweep has already run in this process.
    private static var hasRun = false

    /// Removes the preview files an interrupted exit left behind, the
    /// first time it is asked, and never again.
    ///
    /// Only the files the app owns go;  every other file in the preview
    /// directory stays exactly where it is.
    @discardableResult
    static func run() -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !hasRun else { return 0 }
        hasRun = true
        return AttachmentPreview.removeStalePreviewFiles()
    }

    /// Lets a test ask for the sweep again.
    ///
    /// The sweep runs once per process in the app;  a test process runs
    /// many cases, and each one asks for the sweep by name.
    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        hasRun = false
    }
}
