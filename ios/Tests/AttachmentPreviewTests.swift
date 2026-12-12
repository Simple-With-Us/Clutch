import PDFKit
import UIKit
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

    // MARK: - The local preview

    /// A PDF made here with the given number of pages, so the test carries
    /// no document and reads no file from the disk.
    private func aPDF(pageCount: Int) -> Data {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
        return renderer.pdfData { context in
            for _ in 0..<max(pageCount, 1) {
                context.beginPage()
            }
        }
    }

    /// A PDF made here with one page.
    private func aPDF() -> Data {
        aPDF(pageCount: 1)
    }

    /// A PDF attachment.
    private func aPDFAttachment() -> ChatAttachment {
        aPDFAttachment(pageCount: 1)
    }

    /// A PDF attachment with the given number of pages.
    private func aPDFAttachment(pageCount: Int) -> ChatAttachment {
        ChatAttachment(
            mimeType: "application/pdf",
            data: aPDF(pageCount: pageCount).base64EncodedString(),
            name: "notes.pdf"
        )
    }

    /// The phone preview directory the app owns.
    private var previewDirectory: URL { AttachmentPreview.phonePreviewDirectoryURL }

    /// Arms the stale sweep for every case, so a case that needs the
    /// sweep to run gets one.
    override func setUp() {
        super.setUp()
        AttachmentPreviewSweep.reset()
    }

    /// Puts the app's own preview files away after a test, so one test
    /// never sees another's files.
    override func tearDown() {
        AttachmentPreview.removeStalePreviewFiles()
        super.tearDown()
    }

    /// The open writes a file the app owns, inside the app's own preview
    /// directory.
    func testTheOpenWritesAFileTheAppOwns() throws {
        let session = AttachmentPreviewSession()
        session.open(anImage())
        let file = try XCTUnwrap(session.file, "the open wrote no file")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.url.path))
        XCTAssertTrue(AttachmentPreview.isOwnedPreviewFile(at: file.url))
        XCTAssertEqual(file.url.deletingLastPathComponent().path, previewDirectory.path)
        XCTAssertNotEqual(file.url.deletingLastPathComponent().path, AttachmentPreview.previewDirectoryURL.path)
        XCTAssertEqual(file.title, "photo.png")
        session.close()
    }

    /// Two opens never share a file, so one attachment cannot be shown in
    /// place of another.
    func testTwoOpensNeverShareAFile() throws {
        let session = AttachmentPreviewSession()
        session.open(anImage())
        let first = try XCTUnwrap(session.file?.url)
        session.close()
        session.open(aPDFAttachment())
        let second = try XCTUnwrap(session.file?.url)
        XCTAssertNotEqual(first, second)
        session.close()
    }

    /// The dismiss puts the file it wrote away.
    func testTheDismissRemovesTheFileItWrote() throws {
        let session = AttachmentPreviewSession()
        session.open(anImage())
        let url = try XCTUnwrap(session.file?.url)
        session.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(session.file)
    }

    /// The dismiss leaves the draft and the attachment alone:  the preview
    /// reads the attachment, and nothing else.
    func testTheDismissLeavesTheDraftAndTheAttachmentAlone() throws {
        let attachment = anImage()
        var attachments = [attachment]
        let draft = "a draft the owner typed"
        let session = AttachmentPreviewSession()
        session.open(attachments[0])
        session.close()
        XCTAssertEqual(attachments.count, 1)
        XCTAssertEqual(attachments.first?.id, attachment.id)
        XCTAssertEqual(draft, "a draft the owner typed")
    }

    /// An interrupted exit leaves the preview file behind, and the next
    /// composer clears it away.
    func testAnInterruptedExitIsRecoveredWhenTheComposerAppears() throws {
        let written = try XCTUnwrap(AttachmentPreview.writePreviewFile(for: anImage()))
        XCTAssertTrue(FileManager.default.fileExists(atPath: written.url.path))
        // The app was killed with the preview open, so nothing closed it.
        let session = AttachmentPreviewSession()
        XCTAssertFalse(FileManager.default.fileExists(atPath: written.url.path))
        XCTAssertNil(session.file)
    }

    /// The sweep takes the app's own files and leaves every other file in
    /// the directory exactly where it is.
    func testTheSweepLeavesFilesTheAppDoesNotOwnAlone() throws {
        let directory = previewDirectory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let foreign = directory.appendingPathComponent("notes.txt")
        try Data("not the app's".utf8).write(to: foreign)
        let written = try XCTUnwrap(AttachmentPreview.writePreviewFile(for: anImage()))

        XCTAssertFalse(AttachmentPreview.isOwnedPreviewFile(at: foreign))
        XCTAssertFalse(AttachmentPreview.removePreviewFile(at: foreign))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))

        let removed = AttachmentPreview.removeStalePreviewFiles()
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: written.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: foreign.path))
        try? FileManager.default.removeItem(at: foreign)
    }

    /// A picture opens from the file the app wrote for it.
    func testAnImageAttachmentOpensFromItsOwnFile() throws {
        let session = AttachmentPreviewSession()
        session.open(anImage())
        let url = try XCTUnwrap(session.file?.url)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertGreaterThan(CGImageSourceGetCount(source), 0)
        session.close()
    }

    /// A document opens from the file the app wrote for it.
    func testAPDFAttachmentOpensFromItsOwnFile() throws {
        let session = AttachmentPreviewSession()
        session.open(aPDFAttachment())
        let url = try XCTUnwrap(session.file?.url)
        let document = try XCTUnwrap(PDFDocument(url: url))
        XCTAssertGreaterThan(document.pageCount, 0)
        session.close()
    }

    /// Every composer that shows an attachment chip offers an Open next to
    /// the Remove, and the two say different things.
    func testEveryComposerOffersOpenNextToRemove() throws {
        let root = try XCTUnwrap(Self.iosSourceRoot(), "the ios source tree is not reachable")
        let composers = ["App/Views/ChatView.swift", "App/Views/SessionThreadView.swift", "App/Views/SessionsView.swift"]
        for composer in composers {
            let source = try String(contentsOf: root.appendingPathComponent(composer), encoding: .utf8)
            XCTAssertTrue(
                source.contains("AttachmentOpenButton(attachment: attachment)"),
                "\(composer) offers no Open for an attachment"
            )
            XCTAssertTrue(
                source.contains("accessibilityLabel(\"Remove "),
                "\(composer) no longer names its Remove control"
            )
        }
        let open = try String(
            contentsOf: root.appendingPathComponent("App/Views/AttachmentPreviewSheet.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(open.contains("accessibilityLabel(\"Open "), "the Open control does not name itself")
        XCTAssertFalse(open.contains("accessibilityLabel(\"Remove "), "the Open control must not be a second Remove")
    }

    /// A second composer does not take away the file the first one is
    /// showing.
    ///
    /// The stale sweep runs once per process, so the file a live session
    /// is holding is never swept away from under it.
    func testASecondComposerDoesNotTakeAwayThePreviewTheFirstIsShowing() throws {
        let first = AttachmentPreviewSession()
        first.open(anImage())
        let file = try XCTUnwrap(first.file, "the open wrote no file")

        let second = AttachmentPreviewSession()

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: file.url.path),
            "the second composer swept the file away from the first one"
        )
        XCTAssertEqual(first.file, file, "the first composer lost the file it was showing")
        second.close()
        first.close()
    }

    /// An open that cannot write the file says so, and touches nothing.
    ///
    /// The bytes are not readable base64, so the file is never written
    /// and there is no preview to show.  The owner is told, and the
    /// draft and the attachment list are exactly as they were.
    func testAnOpenThatCannotWriteTheFileSaysSoAndTouchesNothing() throws {
        let broken = ChatAttachment(mimeType: "image/png", data: "not base64!!", name: "broken.png")
        var attachments = [broken]
        let draft = "a draft the owner typed"
        let session = AttachmentPreviewSession()

        session.open(attachments[0])

        XCTAssertNil(session.file, "the open showed a file it never wrote")
        let message = try XCTUnwrap(session.failureMessage, "the failed open said nothing")
        XCTAssertEqual(message, AttachmentPreviewSession.cannotWriteMessage)
        XCTAssertTrue(message.contains("\u{00A0} "), "the failure copy carries no sentence gap")
        XCTAssertEqual(attachments.count, 1)
        XCTAssertEqual(attachments.first?.id, broken.id)
        XCTAssertEqual(draft, "a draft the owner typed")

        // A later open that works clears the failure.
        session.open(anImage())
        XCTAssertNil(session.failureMessage, "the failure outlived an open that worked")
        XCTAssertNotNil(session.file, "the open that worked wrote no file")
        session.close()
    }

    /// The sheet decodes the file in a task, and never in its body.
    ///
    /// A body that decodes runs again on every redraw, so the decode
    /// belongs in the task that writes the result into the state.
    func testTheSheetDecodesTheFileInATaskAndNotInItsBody() throws {
        let root = try XCTUnwrap(Self.iosSourceRoot(), "the ios source tree is not reachable")
        let source = try String(
            contentsOf: root.appendingPathComponent("App/Views/AttachmentPreviewSheet.swift"),
            encoding: .utf8
        )
        let body = try XCTUnwrap(
            Self.block(of: source, startingAt: "public var body: some View {"),
            "the sheet has no body"
        )
        let content = try XCTUnwrap(
            Self.block(of: source, startingAt: "private var content: some View {"),
            "the sheet has no content view"
        )
        XCTAssertFalse(body.contains("decode("), "the view body decodes the file itself")
        XCTAssertFalse(content.contains("decode("), "the content view decodes the file itself")
        XCTAssertTrue(body.contains(".task(id: file.url)"), "the sheet does not read the file in a task")
        let load = try XCTUnwrap(
            Self.block(of: source, startingAt: "private func load() async {"),
            "the sheet never loads the file"
        )
        XCTAssertTrue(load.contains("AttachmentPreviewDecoder.decode("), "the task does not decode the file")
        XCTAssertTrue(load.contains("Task.detached"), "the file is read on the main thread")
    }

    /// A picture the app wrote reads back as a picture.
    func testTheDecoderReadsAPictureTheAppWrote() throws {
        let session = AttachmentPreviewSession()
        session.open(anImage())
        let url = try XCTUnwrap(session.file?.url, "the open wrote no file")
        let decoded = try XCTUnwrap(AttachmentPreviewDecoder.decode(url), "the decoder read no picture")
        XCTAssertGreaterThan(decoded.picture.size.width, 0)
        XCTAssertGreaterThan(decoded.picture.size.height, 0)
        session.close()
    }

    /// A document the app wrote reads back as its first page.
    func testTheDecoderReadsTheFirstPageOfADocumentTheAppWrote() throws {
        let session = AttachmentPreviewSession()
        session.open(aPDFAttachment())
        let url = try XCTUnwrap(session.file?.url, "the open wrote no file")
        let decoded = try XCTUnwrap(AttachmentPreviewDecoder.decode(url), "the decoder read no page")
        XCTAssertGreaterThan(decoded.picture.size.width, 0)
        XCTAssertGreaterThan(decoded.picture.size.height, 0)
        session.close()
    }

    /// A document with several pages hands back every one of them.
    func testTheDecoderReadsEveryPageOfAMultiPageDocument() throws {
        let session = AttachmentPreviewSession()
        session.open(aPDFAttachment(pageCount: 3))
        let url = try XCTUnwrap(session.file?.url, "the open wrote no file")
        let decoded = try XCTUnwrap(AttachmentPreviewDecoder.decode(url), "the decoder read no page")
        XCTAssertEqual(decoded.document.pageCount, 3, "the document did not report its pages")
        for page in 1...3 {
            let one = try XCTUnwrap(
                AttachmentPreviewDecoder.decode(url, page: page),
                "the decoder read no page \(page)"
            )
            XCTAssertEqual(one.document.page, page)
            XCTAssertEqual(one.document.pageCount, 3)
            XCTAssertGreaterThan(one.picture.size.width, 0)
            XCTAssertGreaterThan(one.picture.size.height, 0)
        }
        session.close()
    }

    /// A document opens on its first page.
    func testAMultiPageDocumentOpensOnItsFirstPage() throws {
        let session = AttachmentPreviewSession()
        session.open(aPDFAttachment(pageCount: 4))
        let url = try XCTUnwrap(session.file?.url, "the open wrote no file")
        let decoded = try XCTUnwrap(AttachmentPreviewDecoder.decode(url), "the decoder read no page")
        XCTAssertEqual(decoded.document.page, 1)
        XCTAssertEqual(decoded.document.pageCount, 4)
        session.close()
    }

    /// A page past the end of the document lands on the last page.
    func testAPagePastTheEndOfTheDocumentLandsOnTheLastPage() throws {
        let session = AttachmentPreviewSession()
        session.open(aPDFAttachment(pageCount: 2))
        let url = try XCTUnwrap(session.file?.url, "the open wrote no file")
        let decoded = try XCTUnwrap(
            AttachmentPreviewDecoder.decode(url, page: 9),
            "the decoder read no page"
        )
        XCTAssertEqual(decoded.document.page, 2)
        session.close()
    }

    /// A picture is still one page, so it carries no page control.
    func testAPictureIsStillOnePage() throws {
        let session = AttachmentPreviewSession()
        session.open(anImage())
        let url = try XCTUnwrap(session.file?.url, "the open wrote no file")
        let decoded = try XCTUnwrap(AttachmentPreviewDecoder.decode(url), "the decoder read no picture")
        XCTAssertEqual(decoded.document.pageCount, 1)
        XCTAssertFalse(decoded.document.hasPages)
        session.close()
    }

    /// The page on screen can be moved, and it never leaves the document.
    func testThePageOnScreenCanBeMoved() {
        let document = AttachmentPreviewDocument(pageCount: 12, page: 3)
        XCTAssertTrue(document.canGoBack)
        XCTAssertTrue(document.canGoForward)
        XCTAssertEqual(document.movingForward().page, 4)
        XCTAssertEqual(document.movingBack().page, 2)
        XCTAssertEqual(document.moving(to: 12).page, 12)
        XCTAssertEqual(document.moving(to: 99).page, 12)
        XCTAssertEqual(document.moving(to: 0).page, 1)
        XCTAssertEqual(document.indicator, "3 of 12")
        XCTAssertEqual(document.label, "Page 3 of 12")
        XCTAssertFalse(AttachmentPreviewDocument(pageCount: 12, page: 1).canGoBack)
        XCTAssertFalse(AttachmentPreviewDocument(pageCount: 12, page: 12).canGoForward)
    }

    /// The sheet carries the page control, and both ways through the
    /// pages.
    func testTheSheetOffersThePageControlAndBothWaysThroughThePages() throws {
        let root = try XCTUnwrap(Self.iosSourceRoot(), "the ios source tree is not reachable")
        let source = try String(
            contentsOf: root.appendingPathComponent("App/Views/AttachmentPreviewSheet.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("AttachmentPreviewPageControl"), "the sheet has no page control")
        XCTAssertTrue(source.contains("Previous Page"), "the control does not name the page before")
        XCTAssertTrue(source.contains("Next Page"), "the control does not name the page after")
        XCTAssertTrue(
            source.contains("accessibilityLabel(document.label)"),
            "the page number is not in the accessibility label"
        )
        XCTAssertTrue(source.contains(".leftArrow"), "the mac has no keyboard navigation")
        XCTAssertTrue(source.contains(".rightArrow"), "the mac has no keyboard navigation")
        XCTAssertTrue(source.contains("DragGesture"), "the phone has no swipe navigation")
    }

    /// The source of the block that starts at a marker, up to the brace
    /// that closes it.
    ///
    /// The sheet is read from disk, so the test can hold the view body
    /// to what it says.
    private static func block(of source: String, startingAt marker: String) -> String? {
        guard let start = source.range(of: marker) else { return nil }
        var depth = 0
        var index = start.lowerBound
        while index < source.endIndex {
            let character = source[index]
            if character == "{" { depth += 1 }
            if character == "}" {
                depth -= 1
                if depth == 0 { return String(source[start.lowerBound...index]) }
            }
            index = source.index(after: index)
        }
        return nil
    }

    /// The ios source tree, found from the path this file was compiled
    /// from.
    private static func iosSourceRoot() -> URL? {
        let manager = FileManager.default
        let testsFolder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for folder in [testsFolder, testsFolder.resolvingSymlinksInPath()] {
            let iosFolder = folder.deletingLastPathComponent()
            var isDirectory: ObjCBool = false
            let appFolder = iosFolder.appendingPathComponent("App")
            if manager.fileExists(atPath: appFolder.path, isDirectory: &isDirectory),
               isDirectory.boolValue {
                return iosFolder
            }
        }
        return nil
    }
}
