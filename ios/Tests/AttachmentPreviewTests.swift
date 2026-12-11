import XCTest
@testable import Clutch

/// E5: the attachments a composer shows.
///
/// A composer has to be honest about an attachment: an image gets a
/// thumbnail, a file that is not an image gets a document mark, an image
/// whose bytes cannot be decoded says the preview is unavailable, and an
/// attachment with nothing in it shows nothing at all.  The mapping and
/// the size format are pure functions of the attachment, so they are
/// asserted here without a device, a network or a chat turn.
final class AttachmentPreviewTests: XCTestCase {
    /// A one by one PNG, small enough to sit in a test.
    private static let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII="

    /// A file that is not an image.
    private func aDocument() -> ChatAttachment {
        ChatAttachment(mimeType: "application/pdf", data: "JVBERi0=", name: "notes.pdf")
    }

    /// An image the platform can read.
    private func anImage() -> ChatAttachment {
        ChatAttachment(mimeType: "image/png", data: Self.pngBase64, name: "photo.png")
    }

    /// An image whose bytes are not a picture.
    private func aBrokenImage() -> ChatAttachment {
        ChatAttachment(mimeType: "image/png", data: "bm90IGFuIGltYWdl", name: "broken.png")
    }

    /// An image attachment reads as a thumbnail.
    func testAnImageAttachmentReadsAsAThumbnail() {
        XCTAssertEqual(AttachmentPreview.presentation(for: anImage()), .thumbnail)
    }

    /// A file that is not an image reads as a document mark, not as a
    /// picture.
    func testANonImageAttachmentReadsAsADocumentMark() {
        XCTAssertEqual(AttachmentPreview.presentation(for: aDocument()), .document)
    }

    /// The document mark is a document, never a broken image.
    func testTheDocumentMarkIsADocument() {
        XCTAssertEqual(AttachmentPreview.presentation(for: aDocument()).symbolName, "doc")
    }

    /// An image whose bytes are not a picture says the preview is
    /// unavailable instead of showing an empty frame.
    func testAnUndecodableImageReadsAsUnavailable() {
        let presentation = AttachmentPreview.presentation(for: aBrokenImage())
        XCTAssertEqual(presentation, .unavailable)
        XCTAssertEqual(presentation.note, "Preview unavailable")
    }

    /// A picture that can be drawn carries no warning.
    func testAPictureThatCanBeDrawnCarriesNoWarning() {
        XCTAssertNil(AttachmentPreview.presentation(for: anImage()).note)
        XCTAssertNil(AttachmentPreview.presentation(for: aDocument()).note)
    }

    /// No attachment reads as the empty state, not as a frame.
    func testNoAttachmentReadsAsTheEmptyState() {
        XCTAssertEqual(AttachmentPreview.presentation(for: nil), .empty)
        XCTAssertNil(AttachmentPreview.presentation(for: nil).symbolName)
    }

    /// An attachment with no data reads as the empty state too.
    func testAnAttachmentWithNoDataReadsAsTheEmptyState() {
        let attachment = ChatAttachment(mimeType: "image/png", data: "", name: "empty.png")
        XCTAssertEqual(AttachmentPreview.presentation(for: attachment), .empty)
    }

    /// The size is the real size of the payload.
    func testTheSizeIsTheRealSizeOfThePayload() {
        let attachment = anImage()
        XCTAssertEqual(AttachmentPreview.byteCount(of: attachment), 68)
        XCTAssertEqual(AttachmentPreview.sizeLabel(for: attachment), "68 B")
    }

    /// A payload that cannot be read says the size is unknown rather than
    /// claiming a size it does not have.
    func testAPayloadThatCannotBeReadSaysTheSizeIsUnknown() {
        let attachment = ChatAttachment(mimeType: "image/png", data: "not base64!!", name: "x.png")
        XCTAssertNil(AttachmentPreview.byteCount(of: attachment))
        XCTAssertEqual(AttachmentPreview.sizeLabel(for: attachment), AttachmentPreview.unknownSize)
    }

    /// Zero bytes reads as zero.
    func testZeroBytesReadsAsZero() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 0), "0 B")
    }

    /// A kilobyte is 1024 bytes.
    func testOneKilobyteReadsAsOneKilobyte() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1024), "1 KB")
    }

    /// A megabyte is 1024 kilobytes.
    func testOneMegabyteReadsAsOneMegabyte() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1024 * 1024), "1 MB")
    }

    /// A gigabyte is 1024 megabytes.
    func testOneGigabyteReadsAsOneGigabyte() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1024 * 1024 * 1024), "1 GB")
    }

    /// A fractional size keeps one decimal place.
    func testAFractionalSizeKeepsOneDecimalPlace() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1536), "1.5 KB")
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1024 * 1024 * 3 / 2), "1.5 MB")
    }

    /// The size string names the unit it uses.
    func testTheSizeStringNamesItsUnit() {
        XCTAssertTrue(AttachmentPreview.humanSize(bytes: 512).hasSuffix(" B"))
        XCTAssertTrue(AttachmentPreview.humanSize(bytes: 1024).hasSuffix(" KB"))
        XCTAssertTrue(AttachmentPreview.humanSize(bytes: 1024 * 1024).hasSuffix(" MB"))
        XCTAssertTrue(AttachmentPreview.humanSize(bytes: 1024 * 1024 * 1024).hasSuffix(" GB"))
    }

    /// A size that rounds up reads in the unit it rounded into.
    func testASizeThatRoundsUpReadsInTheUnitItRoundedInto() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1024 * 1024 - 1), "1 MB")
    }

    /// A size below the first unit stays in bytes.
    func testASizeBelowTheFirstUnitStaysInBytes() {
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 512), "512 B")
        XCTAssertEqual(AttachmentPreview.humanSize(bytes: 1023), "1023 B")
    }

    /// A hostile attachment id cannot walk out of the preview directory.
    func testTheTemporaryFileNameNeverCarriesHostTextIntoThePath() {
        let attachment = ChatAttachment(id: "../../etc/passwd", mimeType: "image/png", data: Self.pngBase64, name: "photo.png")
        let name = AttachmentPreview.temporaryFileName(for: attachment)
        XCTAssertFalse(name.contains("/"))
        XCTAssertFalse(name.contains(".."))
        XCTAssertTrue(name.hasSuffix(".png"))
    }

    /// The temporary file lands inside the preview directory, whatever the
    /// attachment id says.
    func testTheTemporaryFileLandsInsideThePreviewDirectory() {
        let attachment = ChatAttachment(id: "../../escape", mimeType: "image/png", data: Self.pngBase64, name: "photo.png")
        let url = AttachmentPreview.temporaryFileURL(for: attachment)
        let directory = url.deletingLastPathComponent()
        XCTAssertEqual(directory.lastPathComponent, AttachmentPreview.previewDirectoryName)
        XCTAssertTrue(directory.path.hasPrefix(FileManager.default.temporaryDirectory.path))
        XCTAssertFalse(url.lastPathComponent.contains("/"))
    }

    /// Two attachments never share a temporary file.
    func testTwoAttachmentsNeverShareATemporaryFile() {
        let first = ChatAttachment(id: "same", mimeType: "image/png", data: Self.pngBase64, name: "a.png")
        let second = ChatAttachment(id: "same", mimeType: "image/png", data: Self.pngBase64, name: "b.png")
        XCTAssertNotEqual(AttachmentPreview.temporaryFileName(for: first), AttachmentPreview.temporaryFileName(for: second))
    }

    /// A media type with no extension still gets a safe one.
    func testAMediaTypeWithNoExtensionStillGetsASafeOne() {
        let attachment = ChatAttachment(id: "x", mimeType: "not-a-media-type", data: "", name: "x")
        XCTAssertEqual(AttachmentPreview.temporaryFileName(for: attachment).hasSuffix(".bin"), true)
    }

    /// An extension can never hold a separator or a dot-dot.
    func testAnExtensionNeverHoldsASeparatorOrADotDot() {
        XCTAssertFalse(AttachmentPreview.safeExtension(for: "image/png").contains("/"))
        XCTAssertFalse(AttachmentPreview.safeExtension(for: "image/png").contains(".."))
        XCTAssertFalse(AttachmentPreview.safeExtension(for: "../../../x").contains("/"))
    }
}
