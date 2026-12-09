import SwiftUI
import QuickLookUI

/// An attachment written to a temporary file, ready for Quick Look.
struct PreviewedAttachment: Identifiable {
    let id: String
    let url: URL
    let title: String
}

/// Quick Look for a composer attachment.
///
/// The attachment travels as base64 in the chat request, so opening one
/// means writing its bytes to a temporary file and handing that file to
/// Quick Look.  The file name is a UUID inside the shared preview
/// directory, so nothing the host sent can point the write somewhere else,
/// and Quick Look shows the name the owner gave the file.
///
/// The Mac app uses `QLPreviewView`, the view macOS ships.  The iOS-only
/// `QLPreviewController` does not exist on this platform.
struct AttachmentQuickLookView: NSViewRepresentable {
    let url: URL
    let title: String

    func makeNSView(context: Context) -> QLPreviewView {
        let view: QLPreviewView = QLPreviewView(frame: .zero, style: .normal)
        view.autostarts = true
        view.previewItem = PreviewItem(url: url, title: title)
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        let item = PreviewItem(url: url, title: title)
        let current = view.previewItem as? PreviewItem
        guard current?.url != item.url || current?.title != item.title else { return }
        view.previewItem = item
    }

    /// The file Quick Look opens, with the name the owner gave it.
    final class PreviewItem: NSObject, QLPreviewItem {
        let url: URL
        let title: String

        init(url: URL, title: String) {
            self.url = url
            self.title = title
        }

        var previewItemURL: URL { url }
        var previewItemTitle: String? { title }
    }
}

/// Writes an attachment's bytes to a temporary file Quick Look can open.
enum AttachmentQuickLook {
    /// The temporary file for an attachment, or nil when its bytes cannot
    /// be read or written.
    static func temporaryFile(for attachment: ChatAttachment) -> PreviewedAttachment? {
        guard let data = Data(base64Encoded: attachment.data) else { return nil }
        let directory = AttachmentPreview.previewDirectoryURL
        let url = AttachmentPreview.temporaryFileURL(for: attachment)
        // The file name is a UUID inside the preview directory, so the
        // write can only land there.  The check says so out loud.
        guard url.deletingLastPathComponent().path == directory.path else { return nil }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return PreviewedAttachment(id: attachment.id, url: url, title: attachment.displayName)
    }

    /// The name of the temporary file for an attachment.
    ///
    /// It is a UUID and an extension taken from the media type, so nothing
    /// the host sent can point the file outside the preview directory.
    static func fileName(for attachment: ChatAttachment) -> String {
        AttachmentPreview.temporaryFileName(for: attachment)
    }

    /// Removes a temporary file, ignoring a file that is already gone.
    static func remove(_ attachment: PreviewedAttachment) {
        try? FileManager.default.removeItem(at: attachment.url)
    }
}
