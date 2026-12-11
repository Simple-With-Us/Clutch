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

    /// Why the last open failed, or nil when the last open worked.
    ///
    /// An attachment the app cannot write leaves nothing to show, so the
    /// open says so instead of doing nothing at all.
    @Published public var failureMessage: String?

    /// The file the session is holding, kept apart from the published
    /// value so a dismissal that clears the binding still finds the file
    /// to put away.
    private var held: AttachmentPreviewFile?

    /// What the app says when the file for a preview cannot be written.
    public static let cannotWriteMessage = Copy.gap(
        "This file could not be shown.",
        "The attachment was not removed."
    )

    public init() {
        // A preview that was open when the app was killed leaves its file
        // behind.  The first composer of the run clears those away, and
        // only the files the app owns.  The sweep runs once per process,
        // so a second composer never takes the file a live one is
        // showing away.
        AttachmentPreviewSweep.run()
    }

    /// Opens an attachment for preview.
    ///
    /// The bytes are written to a fresh file the app owns, so the preview
    /// reads the same bytes the turn would carry.  A file that cannot be
    /// written says so, and leaves the draft and the attachment alone.
    public func open(_ attachment: ChatAttachment) {
        close()
        guard let written = AttachmentPreview.writePreviewFile(for: attachment) else {
            failureMessage = Self.cannotWriteMessage
            return
        }
        held = written
        file = written
        failureMessage = nil
    }

    /// Closes the preview and puts the file away.
    public func close() {
        if let held { AttachmentPreview.removePreviewFile(at: held.url) }
        held = nil
        file = nil
    }

    /// Forgets the failure, so the notice goes away.
    public func clearFailure() {
        failureMessage = nil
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

    /// What the sheet is showing right now.
    @State private var state: PreviewState = .loading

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
                .task(id: file.url) { await load() }
        }
    }

    /// What the sheet can be showing.
    private enum PreviewState {
        /// The file is still being read.
        case loading
        /// The picture the file holds.
        case picture(Image)
        /// The file holds nothing the platform can draw.
        case unsupported
    }

    /// The preview itself, or a sentence saying there is none.
    @ViewBuilder
    private var content: some View {
        switch state {
        case .loading:
            ProgressView()
                .padding(ClutchSpacing.gutter)
        case .picture(let image):
            image
                .resizable()
                .scaledToFit()
                .padding(ClutchSpacing.gutter)
        case .unsupported:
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

    /// Reads the file once, off the main thread.
    ///
    /// The read is the expensive part of a preview, so it happens away
    /// from the main thread and the result lands in the state.  The
    /// sheet then draws that result as often as it likes, without
    /// reading the file again.
    @MainActor
    private func load() async {
        let url = file.url
        let decoded = await Task.detached(priority: .userInitiated) {
            AttachmentPreviewDecoder.decode(url)
        }.value
        if let decoded {
            state = .picture(decoded.swiftUIImage)
        } else {
            state = .unsupported
        }
    }
}

/// A picture read out of a preview file.
///
/// The picture crosses a thread boundary on its way back to the main
/// thread, and it is only ever drawn from there.
struct DecodedPreview: @unchecked Sendable {
    /// The picture the file holds.
    let picture: AttachmentPreviewDecoder.Picture

    /// The picture, as the view draws it.
    var swiftUIImage: Image {
        #if os(iOS)
        return Image(uiImage: picture)
        #elseif os(macOS)
        return Image(nsImage: picture)
        #endif
    }
}

/// The reader for a preview file.
///
/// The read is the heavy part of a preview:  an ImageIO thumbnail of a
/// picture, or a PDFKit render of the first page of a document.  It runs
/// away from the main thread, so a redraw of the sheet never pays for it
/// a second time.
enum AttachmentPreviewDecoder {
    /// The picture type the platform draws.
    #if os(iOS)
    typealias Picture = UIImage
    #elseif os(macOS)
    typealias Picture = NSImage
    #endif

    /// The picture in the file, or nil when the file holds nothing the
    /// platform can draw.
    ///
    /// An image is read and downsampled at decode time, and a document is
    /// read through PDFKit.  Nothing here reaches the network or a chat
    /// turn:  the preview is the bytes the attachment already carried.
    static func decode(_ url: URL) -> DecodedPreview? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 {
            let options: CFDictionary = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
            ] as CFDictionary
            if let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                return DecodedPreview(picture: platformImage(picture))
            }
        }
        if let document = PDFDocument(url: url), let page = document.page(at: 0) {
            return DecodedPreview(picture: documentImage(page))
        }
        return nil
    }

    #if os(iOS)
    private static func platformImage(_ picture: CGImage) -> UIImage {
        UIImage(cgImage: picture)
    }

    private static func documentImage(_ page: PDFPage) -> UIImage {
        page.thumbnail(of: CGSize(width: 1200, height: 1600), for: .mediaBox)
    }
    #elseif os(macOS)
    private static func platformImage(_ picture: CGImage) -> NSImage {
        NSImage(
            cgImage: picture,
            size: NSSize(width: CGFloat(picture.width), height: CGFloat(picture.height))
        )
    }

    private static func documentImage(_ page: PDFPage) -> NSImage {
        page.thumbnail(of: CGSize(width: 1200, height: 1600), for: .mediaBox)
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
        VStack(spacing: ClutchSpacing.snug) {
            if let message = session.failureMessage {
                ClutchErrorBanner(
                    state: ClutchErrorBannerState(
                        severity: .error,
                        message: message,
                        isDismissable: true
                    ),
                    onDismiss: { session.clearFailure() }
                )
            }
            content
        }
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
