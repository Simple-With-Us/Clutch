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

    /// The directory the previewable copies of attachments live in.
    public static var previewDirectoryURL: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent(previewDirectoryName, isDirectory: true)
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

    // MARK: - Opening on the phone

    /// The directory the files the phone opens live in.
    ///
    /// The phone's files sit in their own directory inside the preview
    /// directory, so the cleanup that removes what an interrupted run left
    /// behind can never reach a file the Mac app opened, and never reaches
    /// anything else on the device.
    public static var openedDirectoryURL: URL {
        previewDirectoryURL.appendingPathComponent("opened", isDirectory: true)
    }

    /// The file an attachment's bytes are written to so the phone can open it.
    public static func openedFileURL(for attachment: ChatAttachment) -> URL {
        openedDirectoryURL.appendingPathComponent(temporaryFileName(for: attachment))
    }

    /// Writes an attachment's bytes to a file the phone can open.
    ///
    /// The name is a fresh UUID inside the phone's own directory, so
    /// nothing the host sent can point the write somewhere else, and two
    /// attachments never share a file.  The check says so out loud.
    public static func writeOpenedFile(for attachment: ChatAttachment) -> URL? {
        guard let data = Data(base64Encoded: attachment.data) else { return nil }
        let directory = openedDirectoryURL
        let url = openedFileURL(for: attachment)
        guard url.deletingLastPathComponent().path == directory.path else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return url
    }

    /// Removes a file the phone wrote for a preview, and nothing else.
    ///
    /// A file outside the phone's own directory is left alone:  the cleanup
    /// only ever touches the files the app owns.
    public static func removeOpenedFile(at url: URL) {
        guard url.deletingLastPathComponent().path == openedDirectoryURL.path else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// Removes the files an interrupted run left behind.
    ///
    /// An app that was killed with a preview open leaves its file on disk,
    /// so the next run clears the phone's own directory of what it owns.
    /// Files outside that directory are never touched.
    @discardableResult
    public static func sweepOpenedFiles() -> Int {
        let manager = FileManager.default
        let directory = openedDirectoryURL
        guard let names = try? manager.contentsOfDirectory(atPath: directory.path) else { return 0 }
        var removed = 0
        for name in names {
            removeOpenedFile(at: directory.appendingPathComponent(name))
            removed += 1
        }
        return removed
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


/// An attachment written to a file so the phone can open it.
///
/// The file is the app's own:  it lives in the phone's preview directory
/// under a name the app chose, and it is removed when the preview closes.
public struct OpenedAttachment: Identifiable, Equatable {
    public let id: String
    public let url: URL
    public let title: String

    public init(id: String, url: URL, title: String) {
        self.id = id
        self.url = url
        self.title = title
    }
}
