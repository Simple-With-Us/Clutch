import SwiftUI
import QuickLookUI
import UniformTypeIdentifiers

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
/// Quick Look.  The temporary file is named after the attachment id, so a
/// name that came from a paste can never point outside the temporary
/// directory, and Quick Look shows the name the owner gave the file.
struct AttachmentQuickLookView: NSViewControllerRepresentable {
    let url: URL
    let title: String

    func makeNSViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateNSViewController(_ controller: QLPreviewController, context: Context) {
        controller.reloadData()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url, title: title)
    }

    /// Hands Quick Look the one file it opens.
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        private let url: URL
        private let title: String

        init(url: URL, title: String) {
            self.url = url
            self.title = title
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(
            _ controller: QLPreviewController,
            previewItemAt index: Int
        ) -> QLPreviewItem {
            PreviewItem(url: url, title: title)
        }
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
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("clutch-attachments", isDirectory: true)
        let url = directory.appendingPathComponent(fileName(for: attachment))
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        } catch {
            return nil
        }
        return PreviewedAttachment(id: attachment.id, url: url, title: attachment.displayName)
    }

    /// The name of the temporary file.  It is the attachment id, so a name
    /// that came from a paste can never point outside the temporary
    /// directory.
    static func fileName(for attachment: ChatAttachment) -> String {
        let ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension ?? "bin"
        let stem = attachment.id.isEmpty ? "attachment" : attachment.id.replacingOccurrences(of: "/", with: "-")
        return "\(stem).\(ext)"
    }

    /// Removes a temporary file, ignoring a file that is already gone.
    static func remove(_ attachment: PreviewedAttachment) {
        try? FileManager.default.removeItem(at: attachment.url)
    }
}
