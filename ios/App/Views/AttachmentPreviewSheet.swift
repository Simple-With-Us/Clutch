import ImageIO
import PDFKit
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// The one attachment a composer has open.
///
/// The session holds a file and nothing else.  The draft and the
/// attachment list belong to the composer:  opening a preview reads the
/// attachment, and closing it puts the file away, and neither one touches
/// the draft or removes the attachment.
public final class AttachmentPreviewSession: ObservableObject {
    /// The file being previewed, or nil when nothing is open.
    @Published public var file: AttachmentPreviewFile?

    /// The file the session is holding, kept apart from the published
    /// value so a dismissal that clears the binding still finds the file
    /// to put away.
    private var held: AttachmentPreviewFile?

    public init() {
        // A preview that was open when the app was killed leaves its file
        // behind.  The session clears those away when it appears, and
        // only the files the app owns.
        AttachmentPreview.removeStalePreviewFiles()
    }

    /// Opens an attachment for preview.
    ///
    /// The bytes are written to a fresh file the app owns, so the preview
    /// reads the same bytes the turn would carry.
    public func open(_ attachment: ChatAttachment) {
        close()
        let written = AttachmentPreview.writePreviewFile(for: attachment)
        held = written
        file = written
    }

    /// Closes the preview and puts the file away.
    public func close() {
        if let held { AttachmentPreview.removePreviewFile(at: held.url) }
        held = nil
        file = nil
    }
}

/// The local preview of one attachment.
///
/// The sheet shows the file the app wrote for the attachment:  the image
/// itself for a picture,  the first page for a document,  and a plain
/// sentence for anything the platform cannot draw.  Closing it never
/// touches the draft or the attachment.
public struct AttachmentPreviewSheet: View {
    /// The file being previewed.
    public var file: AttachmentPreviewFile

    @Environment(\.dismiss) private var dismiss

    public init(file: AttachmentPreviewFile) {
        self.file = file
    }

    public var body: some View {
        NavigationStack {
            content
                .navigationTitle(file.title)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
    }

    /// The preview itself, or a sentence saying there is none.
    @ViewBuilder
    private var content: some View {
        if let image = Self.previewImage(for: file.url) {
            image
                .resizable()
                .scaledToFit()
                .padding(ClutchSpacing.gutter)
        } else {
            VStack(spacing: ClutchSpacing.base) {
                Image(systemName: "doc")
                    .font(.largeTitle)
                    .foregroundStyle(.secondary)
                Text("This file cannot be shown here.")
                    .font(ClutchFont.micro)
                    .foregroundStyle(.secondary)
            }
            .padding(ClutchSpacing.gutter)
        }
    }

    /// The picture in a file, or nil when the file holds nothing the
    /// platform can draw.
    ///
    /// An image is read and downsampled at decode time, and a document is
    /// read through PDFKit.  Nothing here reaches the network or a chat
    /// turn:  the preview is the bytes the attachment already carried.
    private static func previewImage(for url: URL) -> Image? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 {
            let options: CFDictionary = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
            ] as CFDictionary
            if let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                return platformImage(picture)
            }
        }
        if let document = PDFDocument(url: url), let page = document.page(at: 0) {
            return documentImage(page)
        }
        return nil
    }

    #if os(iOS)
    private static func platformImage(_ picture: CGImage) -> Image {
        Image(uiImage: UIImage(cgImage: picture))
    }

    private static func documentImage(_ page: PDFPage) -> Image {
        Image(uiImage: page.thumbnail(of: CGSize(width: 1200, height: 1600), for: .mediaBox))
    }
    #elseif os(macOS)
    private static func platformImage(_ picture: CGImage) -> Image {
        Image(nsImage: NSImage(
            cgImage: picture,
            size: NSSize(width: CGFloat(picture.width), height: CGFloat(picture.height))
        ))
    }

    private static func documentImage(_ page: PDFPage) -> Image {
        Image(nsImage: page.thumbnail(of: CGSize(width: 1200, height: 1600), for: .mediaBox))
    }
    #endif
}

/// The Open control on an attachment chip.
///
/// It is its own control, not a second Remove:  one opens the attachment
/// and one takes it away, and each says so to a screen reader.
public struct AttachmentOpenButton: View {
    /// The attachment the button opens.
    public var attachment: ChatAttachment
    /// What happens when the button is pressed.
    public var onOpen: () -> Void

    public init(attachment: ChatAttachment, onOpen: @escaping () -> Void) {
        self.attachment = attachment
        self.onOpen = onOpen
    }

    public var body: some View {
        Button {
            onOpen()
        } label: {
            Image(systemName: "eye")
                .font(ClutchFont.micro)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .clutchFocusRing()
        .clutchTapTarget()
        .accessibilityLabel("Open \(attachment.displayName)")
    }
}

/// Presents the open attachment preview over a surface.
public struct AttachmentPreviewModifier: ViewModifier {
    /// The session holding the open file.
    @ObservedObject var session: AttachmentPreviewSession

    public func body(content: Content) -> some View {
        content
            .sheet(item: $session.file, onDismiss: { session.close() }) { file in
                AttachmentPreviewSheet(file: file)
            }
    }
}

extension View {
    /// Shows the open attachment preview over this surface, and puts the
    /// preview file away when it closes.
    public func attachmentPreview(_ session: AttachmentPreviewSession) -> some View {
        modifier(AttachmentPreviewModifier(session: session))
    }
}
