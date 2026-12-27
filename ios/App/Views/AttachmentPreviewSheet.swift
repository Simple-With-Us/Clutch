import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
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
/// itself for a picture,  a page of the document for a document,  and a
/// plain sentence for anything the platform cannot draw.  A document opens
/// on its first page and carries the control that moves between the
/// pages.  Closing it never touches the draft or the attachment.
public struct AttachmentPreviewSheet: View {
    /// The file being previewed.
    public var file: AttachmentPreviewFile

    /// What the sheet is showing right now.
    @State private var state: PreviewState = .loading

    /// The read that is current.
    ///
    /// A read that lands after the owner has turned to another page must
    /// not put the page the owner left back on screen, so every read
    /// takes a number and only the newest read may change the state.
    @State private var read: Int = 0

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
        /// A page of a document, and the document it belongs to.
        case document(Image, AttachmentPreviewDocument)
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
        case .document(let image, let document):
            documentView(image: image, document: document)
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

    /// How far a swipe has to travel before it turns the page.
    private static let swipeDistance: CGFloat = 60

    /// The page of a document on screen, and the control that moves
    /// between the pages.
    ///
    /// The picture is the page, and the control under it says which page
    /// it is.  On the phone a swipe turns the page, and on the Mac the
    /// arrow keys do the same thing.
    private func documentView(image: Image, document: AttachmentPreviewDocument) -> some View {
        VStack(spacing: ClutchSpacing.base) {
            image
                .resizable()
                .scaledToFit()
                .padding(ClutchSpacing.gutter)
                .accessibilityLabel(document.label)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment: turn(to: document.movingForward().page)
                    case .decrement: turn(to: document.movingBack().page)
                    @unknown default: break
                    }
                }
                #if os(iOS)
                .gesture(
                    DragGesture(minimumDistance: 40)
                        .onEnded { value in
                            if value.translation.width < -Self.swipeDistance {
                                turn(to: document.movingForward().page)
                            } else if value.translation.width > Self.swipeDistance {
                                turn(to: document.movingBack().page)
                            }
                        }
                )
                #endif
            AttachmentPreviewPageControl(
                document: document,
                onPrevious: { turn(to: document.movingBack().page) },
                onNext: { turn(to: document.movingForward().page) }
            )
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
        read += 1
        let token = read
        let url = file.url
        let decoded = await Task.detached(priority: .userInitiated) {
            AttachmentPreviewDecoder.decode(url)
        }.value
        // A read that is no longer the newest one is a read of a file the
        // owner has already left, so it changes nothing.
        guard token == read else { return }
        if let decoded {
            state = previewState(for: decoded)
        } else {
            state = .unsupported
        }
    }

    /// The state a decoded page puts the sheet in.
    ///
    /// A picture is a picture, and it is drawn the way it always was.  A
    /// document with more than one page carries the control that moves
    /// between the pages.
    private func previewState(for decoded: DecodedPreview) -> PreviewState {
        guard decoded.document.hasPages else { return .picture(decoded.swiftUIImage) }
        return .document(decoded.swiftUIImage, decoded.document)
    }

    /// Turns to another page of the document.
    ///
    /// The read happens away from the main thread, the same way the first
    /// page is read, and the result lands in the state.  The turn takes
    /// a number as it happens, so a page that is turned to later is the
    /// page that stays on screen even when an earlier read lands after
    /// it.
    @MainActor
    private func turn(to page: Int) {
        read += 1
        let token = read
        Task { await loadPage(page, token: token) }
    }

    /// Reads one page of the document and puts it on screen.
    ///
    /// A page that has nowhere to go never moves, so the last page stays
    /// the last page.
    @MainActor
    private func loadPage(_ page: Int, token: Int) async {
        guard case .document(_, let document) = state else { return }
        let target = min(max(page, 1), document.pageCount)
        guard target != document.page else { return }
        let url = file.url
        let decoded = await Task.detached(priority: .userInitiated) {
            AttachmentPreviewDecoder.decode(url, page: target)
        }.value
        // The read that lands is the one the owner is waiting for only
        // while it is still the newest one, so a slow decode cannot put
        // back a page the owner has already left.
        guard token == read else { return }
        guard let decoded else { return }
        // The page that comes back is the page that was asked for, so a
        // read of another page changes nothing.
        guard decoded.document.page == target else { return }
        state = .document(decoded.swiftUIImage, decoded.document)
    }
}

/// A picture read out of a preview file.
///
/// The picture crosses a thread boundary on its way back to the main
/// thread, and it is only ever drawn from there.
struct DecodedPreview: @unchecked Sendable {
    /// The picture the file holds.
    let picture: AttachmentPreviewDecoder.Picture

    /// The document the picture came from, and the page of it on screen.
    let document: AttachmentPreviewDocument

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
/// picture, or a page of a document.  It runs away from the main thread,
/// so a redraw of the sheet never pays for it a second time.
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
    /// read page by page.  Nothing here reaches the network or a chat
    /// turn:  the preview is the bytes the attachment already carried.
    static func decode(_ url: URL) -> DecodedPreview? {
        decode(url, page: 1)
    }

    /// The picture of one page of the file, and the document it is from.
    ///
    /// The page is counted from one.  A page past the end of the file
    /// lands on the last page, and a page before the first lands on the
    /// first, so a move that has nowhere to go never shows an empty
    /// frame.
    static func decode(_ url: URL, page: Int) -> DecodedPreview? {
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 {
            let options: CFDictionary = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCache: false,
                kCGImageSourceThumbnailMaxPixelSize: 1600,
            ] as CFDictionary
            let pages = CGImageSourceGetCount(source)
            if isPDF(url, source) {
                let index = min(max(page, 1), pages) - 1
                if let picture = CGImageSourceCreateThumbnailAtIndex(source, index, options) {
                    return DecodedPreview(
                        picture: platformImage(picture),
                        document: AttachmentPreviewDocument(pageCount: pages, page: page)
                    )
                }
            } else if let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options) {
                return DecodedPreview(
                    picture: platformImage(picture),
                    document: AttachmentPreviewDocument(pageCount: 1, page: 1)
                )
            }
        }
        if let document = PDFDocument(url: url), document.pageCount > 0 {
            let index = min(max(page, 1), document.pageCount) - 1
            if let pdfPage = document.page(at: index) {
                return DecodedPreview(
                    picture: documentImage(pdfPage),
                    document: AttachmentPreviewDocument(pageCount: document.pageCount, page: page)
                )
            }
        }
        return nil
    }

    /// Whether the file behind an image source is a PDF.
    ///
    /// The type ImageIO reports is the one that counts, and the file's own
    /// type is the second opinion, so a document never gets drawn as a
    /// single picture.
    private static func isPDF(_ url: URL, _ source: CGImageSource) -> Bool {
        if let type = CGImageSourceGetType(source), (type as String) == UTType.pdf.identifier {
            return true
        }
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey]),
              let contentType = values.contentType else { return false }
        return contentType.conforms(to: .pdf)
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

/// The control that moves between the pages of a document.
///
/// It says which page is on screen, and it carries the two moves a
/// reader needs:  the page before, and the page after.  A move that has
/// nowhere to go says so by being disabled, and the arrow keys on the Mac
/// do exactly what the buttons do.
struct AttachmentPreviewPageControl: View {
    /// The document on screen, and the page of it that is showing.
    let document: AttachmentPreviewDocument
    /// What happens when the reader asks for the page before.
    let onPrevious: () -> Void
    /// What happens when the reader asks for the page after.
    let onNext: () -> Void

    #if os(macOS)
    /// Whether the control holds the keyboard focus, so the arrow keys
    /// reach it.
    @FocusState private var holdsKeyboardFocus: Bool
    #endif

    var body: some View {
        HStack(spacing: ClutchSpacing.cozy) {
            Button(action: onPrevious) {
                Image(systemName: "chevron.left")
                    .font(ClutchFont.micro)
            }
            .disabled(!document.canGoBack)
            .accessibilityLabel("Previous Page")
            .buttonStyle(.plain)
            .clutchTapTarget()
            .clutchFocusRing()

            Text(document.indicator)
                .font(ClutchFont.micro)
                .foregroundStyle(ClutchColor.textSecondary)
                .accessibilityLabel(document.label)

            Button(action: onNext) {
                Image(systemName: "chevron.right")
                    .font(ClutchFont.micro)
            }
            .disabled(!document.canGoForward)
            .accessibilityLabel("Next Page")
            .buttonStyle(.plain)
            .clutchTapTarget()
            .clutchFocusRing()
        }
        #if os(macOS)
        .focusable()
        .focused($holdsKeyboardFocus)
        .focusEffectDisabled()
        .onAppear {
            // The sheet takes the keyboard a moment after it opens, so the
            // focus is asked for one runloop later.
            DispatchQueue.main.async { holdsKeyboardFocus = true }
        }
        .onKeyPress(.leftArrow) {
            guard document.canGoBack else { return .ignored }
            onPrevious()
            return .handled
        }
        .onKeyPress(.rightArrow) {
            guard document.canGoForward else { return .ignored }
            onNext()
            return .handled
        }
        #endif
    }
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
