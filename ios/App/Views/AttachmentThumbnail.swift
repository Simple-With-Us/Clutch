import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import ImageIO

/// The tiny preview in a composer attachment chip.
///
/// An attachment travels as base64 image data, so the chip shows the
/// picture itself instead of a generic icon.  A file that is not an
/// image gets a document mark, and an image whose bytes cannot be
/// decoded gets a warning mark: a chip that cannot preview says so, and
/// it still names and removes the attachment.
public struct AttachmentThumbnail: View {
    public var attachment: ChatAttachment

    public init(attachment: ChatAttachment) {
        self.attachment = attachment
    }

    public var body: some View {
        switch AttachmentPreview.presentation(for: attachment) {
        case .thumbnail:
            thumbnail
        case .document:
            mark("doc")
        case .unavailable:
            mark("exclamationmark.triangle")
        case .empty:
            // Nothing attached, or nothing in it: no frame and no mark.
            EmptyView()
        }
    }

    /// The picture itself, downsampled to thumbnail size at decode time.
    private var thumbnail: some View {
        Group {
            if let image = Self.image(for: attachment) {
                image
                    .resizable()
                    .scaledToFill()
            } else {
                // The bytes looked like an image and the platform still
                // could not draw it, so the chip says so instead of
                // showing an empty frame.
                Image(systemName: "exclamationmark.triangle")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 28, height: 28)
        .clipShape(RoundedRectangle(cornerRadius: ClutchRadius.chip))
        .accessibilityHidden(true)
    }

    /// The mark for an attachment with no picture to show.
    private func mark(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(ClutchFont.micro)
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)
    }

    /// Decoded thumbnails by attachment id, so a re-render never pays
    /// for the base64 and image decode again.  NSCache is thread-safe
    /// and evicts under memory pressure.
    #if os(iOS)
    private static let decodedCache = NSCache<NSString, UIImage>()
    #elseif os(macOS)
    private static let decodedCache = NSCache<NSString, NSImage>()
    #endif

    /// The attachment's image, or nil when its data is not an image the
    /// platform can decode.  Decoded once per attachment and downsampled
    /// to thumbnail size at decode time: a pasted photo can be megabytes,
    /// and the chip shows 28 points of it.
    public static func image(for attachment: ChatAttachment) -> Image? {
        let key = attachment.id as NSString
        #if os(iOS)
        if let cached = decodedCache.object(forKey: key) { return Image(uiImage: cached) }
        guard let decoded = downsampled(data: attachment.data) as? UIImage else { return nil }
        decodedCache.setObject(decoded, forKey: key)
        return Image(uiImage: decoded)
        #elseif os(macOS)
        if let cached = decodedCache.object(forKey: key) { return Image(nsImage: cached) }
        guard let decoded = downsampled(data: attachment.data) as? NSImage else { return nil }
        decodedCache.setObject(decoded, forKey: key)
        return Image(nsImage: decoded)
        #else
        return nil
        #endif
    }

    #if os(iOS) || os(macOS)
    private static func downsampled(data base64: String) -> AnyObject? {
        guard let data = Data(base64Encoded: base64),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: CFDictionary = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: 96,
        ] as CFDictionary
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        #if os(iOS)
        return UIImage(cgImage: thumbnail)
        #else
        // The thumbnail keeps the photo's aspect; sizing the image from
        // its own pixels keeps it, while a fixed square would stretch it.
        return NSImage(
            cgImage: thumbnail,
            size: NSSize(width: CGFloat(thumbnail.width), height: CGFloat(thumbnail.height))
        )
        #endif
    }
    #endif
}
