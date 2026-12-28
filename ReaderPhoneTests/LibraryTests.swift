import UserNotifications
import WebKit
import XCTest
import PDFKit
@testable import ReaderPhone

@MainActor
final class LibraryTests: XCTestCase {
    func testFormatsAndNames() throws {
        for (name, format) in [("Title.2.PDF", PublicationFormat.pdf), ("Book.EPUB", .epub),
                               ("Notes.txt", .plainText), ("Draft.text", .plainText)] {
            let file = ReaderLibraryFile(id: UUID(), folderID: nil, displayName: name, originalFilename: name,
                                         mediaType: "application/octet-stream", byteSize: 0, sha256: nil, status: "ready")
            XCTAssertEqual(file.format, format)
            XCTAssertEqual(file.title, (name as NSString).deletingPathExtension)
        }
        XCTAssertThrowsError(try PublicationFormat.detect(for: URL(filePath: "unsafe.exe")))
    }

    func testDuplicateCopiesUseNewestCheckpointWithoutCombiningDifferentEditions() {
        func file(_ hash: String?) -> ReaderLibraryFile {
            ReaderLibraryFile(id: UUID(), folderID: nil, displayName: "Same title", originalFilename: "book.pdf",
                              mediaType: "application/pdf", byteSize: 1, sha256: hash, status: "ready")
        }
        let a = file("one"), b = file("two"), c = file("one"), d = file(nil), e = file(nil)
        let locator = ReaderLocator(publicationFingerprint: "one", resourceID: "page-5", position: 5, progression: 0.5)
        let state = ReaderCloudReadingState(fileID: c.id, locator: locator, progress: 0.5, lastOpenedAt: .now, updatedAt: .now)
        XCTAssertEqual([a, b, c, d, e].uniqueEditions(places: [c.id: state]), [c, b, d, e])
    }
}

private struct NoCredentials: ReaderCredentialStoring {
    func load() throws -> ReaderAuthSession? { nil }
    func save(_ session: ReaderAuthSession) throws {}
    func remove() throws {}
}

extension LibraryTests {
    private func guest(_ root: URL) -> Library {
        Library(root: root, account: ReaderAccountModel(
            backend: ReaderBackendClient(baseURL: URL(string: "http://127.0.0.1:1")!),
            credentialStore: NoCredentials()
        ))
    }

    func testGuestImportDeduplicationAndOfflineRestart() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Notes.txt")
        try "One\n\nTwo <three>".write(to: source, atomically: true, encoding: .utf8)
        let library = guest(root)
        await library.add(source)
        let book = try XCTUnwrap(library.volume)
        XCTAssertEqual(book.text?.text, "One\n\nTwo <three>")
        library.record(book, resource: "text", position: 5, fraction: 0.3, progress: 0.3)
        await library.add(source)
        XCTAssertEqual(library.files.count, 1)
        try FileManager.default.removeItem(at: source)
        let restarted = guest(root)
        XCTAssertEqual(restarted.places[book.id]?.locator.position, 5)
        await restarted.open(book.file)
        XCTAssertEqual(restarted.volume?.text?.text, book.text?.text)
        XCTAssertNil(restarted.error)
    }

    func testMalformedImportsStayOutOfLibrary() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = guest(root)
        for suffix in ["pdf", "epub", "other"] {
            let source = root.appending(path: "broken." + suffix)
            try Data("invalid".utf8).write(to: source)
            await library.add(source)
            XCTAssertNotNil(library.error)
            XCTAssertTrue(library.files.isEmpty)
            XCTAssertNil(library.volume)
            XCTAssertFalse(library.busy)
        }
    }
}

extension LibraryTests {
    func testXHTMLWithEmptyTitleRendersOnlyRequestedChapter() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let spine = try ["First passage", "Second passage"].enumerated().map { index, passage in
            let text = root.appending(path: "Text", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: text, withIntermediateDirectories: true)
            let url = text.appending(path: "\(index).html")
            let markup = """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title/></head><body><img src="../cover.png"/><p>\(passage)</p></body></html>
            """
            try markup.write(to: url, atomically: true, encoding: .utf8)
            return EPUBResource(id: "part\(index)", href: url.lastPathComponent, mediaType: "application/xhtml+xml",
                                properties: [], fileURL: url)
        }
        let book = EPUBPublication(title: "Test", author: "", fingerprint: "example", rootDirectory: root,
                                   packageURL: root.appending(path: "content.opf"), spine: spine,
                                   tableOfContents: [], coverURL: nil)
        let url = try EPUBContinuousDocumentBuilder.build(publication: book, chapter: 1)
        let html = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(html.contains(root.appending(path: "cover.png").absoluteString))
        XCTAssertTrue(html.contains("Second passage"))
        XCTAssertTrue(html.contains("data-resource-id=\"part1\""))
        XCTAssertFalse(html.contains("First passage"))
        XCTAssertFalse(html.contains("<title/>"))
    }
}

extension LibraryTests {
    func testNotebookRestartAndConcurrentNoteEdit() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = guest(root)
        let locator = ReaderLocator(publicationFingerprint: "example", resourceID: "page-4", position: 22, progression: 0.25)
        let first = ReaderAnnotation(publicationFingerprint: "example", locator: locator, selectedText: "Hello", note: "First")
        let edit = ReaderAnnotation(id: first.id, publicationFingerprint: "example", locator: locator, selectedText: "Hello",
                                    note: "Edited", highlightColor: .moss, createdAt: first.createdAt,
                                    updatedAt: first.updatedAt.addingTimeInterval(2))
        library.keep(first)
        library.keep(edit)
        let snapshot = ReaderAssistantSessionSnapshot(source: nil, draftQuestion: "Follow up", messages: [
            ReaderAssistantMessage(role: .reader, text: "Question"),
            ReaderAssistantMessage(role: .assistant, text: "Answer")
        ])
        let thread = UUID()
        library.storeChat(thread, snapshot: snapshot, owner: nil)
        let restored = guest(root)
        XCTAssertEqual(restored.notebook.highlights, [edit])
        XCTAssertEqual(restored.notebook.chats.first?.snapshot, snapshot)
        var notebook = restored.notebook
        notebook.dirty.insert(edit.id)
        notebook.merge([first], acknowledging: [first])
        XCTAssertEqual(notebook.highlights, [edit])
        XCTAssertTrue(notebook.dirty.contains(edit.id))
        notebook.merge([edit], acknowledging: [edit])
        XCTAssertTrue(notebook.dirty.isEmpty)
    }

    func testPDFSelectionAndRotation() async throws {
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 600, height: 800))
        let data = renderer.pdfData { context in
            context.beginPage()
            ("Reading selection" as NSString).draw(at: CGPoint(x: 42, y: 40), withAttributes: [.font: UIFont.systemFont(ofSize: 20)])
        }
        let document = try XCTUnwrap(PDFDocument(data: data))
        let page = try XCTUnwrap(document.page(at: 0))
        let view = PhonePDFView(frame: CGRect(x: 0, y: 0, width: 360, height: 680))
        view.document = document
        view.displayMode = .singlePage
        view.show(page, marks: [])
        view.layoutIfNeeded()
        for width in [740.0, 390.0, 800.0, 360.0] {
            view.frame = CGRect(x: 0, y: 0, width: width, height: width > 400 ? 300 : 700)
            view.setNeedsLayout()
            view.layoutIfNeeded()
            XCTAssertEqual(view.scaleFactor * 600, width, accuracy: 2)
        }
        let file = ReaderLibraryFile(id: UUID(), folderID: nil, displayName: "Test", originalFilename: "test.pdf",
                                     mediaType: "application/pdf", byteSize: 1, sha256: nil, status: "ready")
        let book = Volume(file: file, url: .temporaryDirectory, fingerprint: "test", epub: nil, text: nil)
        let surface = ReadingSurface()
        surface.pdf = view
        view.setCurrentSelection(page.selection(for: NSRange(location: 0, length: 7)), animate: false)
        let captured = await surface.passage(book: book, index: 0, allowPage: false)
        let selection = try XCTUnwrap(captured)
        XCTAssertEqual(selection.selectedText, "Reading")
        XCTAssertFalse(selection.locator.rectangles.isEmpty)
        let mark = ReaderAnnotation(publicationFingerprint: "test", locator: selection.locator, selectedText: selection.selectedText)
        view.show(page, marks: [mark])
        XCTAssertEqual(page.annotations.count, 1)
        view.show(page, marks: [])
        XCTAssertTrue(page.annotations.isEmpty)
    }
}

private final class PhoneFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let text: String
        switch url.path {
        case "/v1/auth/sign-in":
            text = #"{"session":{"accessToken":"fixture","refreshToken":"fixture","user":{"id":"test"}}}"#
        case "/v1/ai/chat/title":
            text = #"{"response":{"title":"Sample","model":"fixture"}}"#
        case "/v1/ai/chat/stream":
            text = """
            event: delta
            data: {"text":"First "}

            event: delta
            data: {"text":"reply"}

            event: complete
            data: {"finishReason":"stop","model":"fixture"}

            """
        case "/v1/folders": text = #"{"folders":[]}"#
        case "/v1/files": text = #"{"files":[]}"#
        case "/v1/reading-states/sync": text = #"{"readingStates":[]}"#
        case "/v1/annotations/sync": text = #"{"annotations":[]}"#
        default:
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let type = url.path.hasSuffix("stream") ? "text/event-stream" : "application/json"
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension LibraryTests {
    func testStreamingAndAccountIsolation() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PhoneFixture.self]
        let backend = ReaderBackendClient(baseURL: URL(string: "https://reader.invalid/")!, urlSession: URLSession(configuration: config))
        let account = ReaderAccountModel(backend: backend, credentialStore: NoCredentials())
        let library = Library(root: root, account: account)
        await library.signIn("test@example.com", "fixture")
        XCTAssertNil(library.error)
        XCTAssertNotNil(library.synced)
        let assistant = ReaderAssistantSession()
        assistant.draftQuestion = "Question"
        assistant.send(using: account)
        for _ in 0..<100 where assistant.isAnswering { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNil(assistant.errorMessage)
        XCTAssertEqual(assistant.messages.last?.text, "First reply")
        let id = UUID()
        library.storeChat(id, snapshot: assistant.snapshot, owner: account.session?.user.id)
        XCTAssertEqual(library.notebook.chats.count, 1)
        library.signOut()
        XCTAssertTrue(library.notebook.chats.isEmpty)
        library.storeChat(id, snapshot: assistant.snapshot, owner: "test")
        XCTAssertTrue(library.notebook.chats.isEmpty)
        await library.signIn("test@example.com", "fixture")
        XCTAssertEqual(library.notebook.chats.first?.snapshot.messages.last?.text, "First reply")
    }
}

extension LibraryTests {
    func testWebSelectionAndHighlight() async throws {
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        web.loadHTMLString("<body><section class='reader-resource'>Before <b>passage</b> after</section></body>", baseURL: nil)
        for _ in 0..<100 {
            try await Task.sleep(for: .milliseconds(60))
            if !web.isLoading && web.url != nil { break }
        }
        _ = try await web.evaluateJavaScript("""
          const r = document.createRange();
          r.selectNodeContents(document.querySelector('b'));
          getSelection().removeAllRanges(); getSelection().addRange(r); true
        """)
        let surface = ReadingSurface()
        surface.web = web
        let file = ReaderLibraryFile(id: UUID(), folderID: nil, displayName: "Test", originalFilename: "test.txt",
                                     mediaType: "text/plain", byteSize: 1, sha256: nil, status: "ready")
        let volume = Volume(file: file, url: .temporaryDirectory, fingerprint: "test", epub: nil, text: nil)
        let captured = await surface.passage(book: volume, index: 0, allowPage: false)
        let selection = try XCTUnwrap(captured)
        XCTAssertEqual(selection.selectedText, "passage")
        XCTAssertEqual(selection.locator.position, 7)
        ReadingSurface.paint([ReaderAnnotation(publicationFingerprint: "test", locator: selection.locator,
                                               selectedText: selection.selectedText)], in: web)
        let result = try await web.evaluateJavaScript("CSS.highlights.get('lemon')?.size")
        XCTAssertEqual(result as? Int, 1)
    }
}

private struct OfflineCredentials: ReaderCredentialStoring {
    let id: String
    func load() throws -> ReaderAuthSession? {
        ReaderAuthSession(accessToken: "offline", refreshToken: "offline",
                          expiresAt: 1, user: ReaderAuthUser(id: id, email: nil))
    }
    func save(_ session: ReaderAuthSession) throws {}
    func remove() throws {}
}

extension LibraryTests {
    func testSignedInOfflineImportAndRestartWithExpiredToken() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let credentials = OfflineCredentials(id: UUID().uuidString)
        func launch() -> Library {
            Library(root: root, account: ReaderAccountModel(
                backend: ReaderBackendClient(baseURL: URL(string: "http://127.0.0.1:1")!),
                credentialStore: credentials))
        }
        let source = root.appending(path: "offline.txt")
        try "First page\n\nNext page".write(to: source, atomically: true, encoding: .utf8)
        let library = launch()
        await library.add(source)
        let book = try XCTUnwrap(library.volume)
        library.record(book, resource: "text", position: 4, fraction: 0.4, progress: 0.4)
        await library.sync()
        let restored = launch()
        await restored.sync()
        XCTAssertNotNil(restored.session)
        XCTAssertNotNil(restored.error)
        XCTAssertEqual(restored.places[book.id]?.locator.position, 4)
        await restored.open(try XCTUnwrap(restored.files.first))
        XCTAssertEqual(restored.volume?.fingerprint, book.fingerprint)
    }
}

extension LibraryTests {
    func testHandoffAcrossDuplicateImportsHonorsNewerBackwardMove() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Story.txt")
        try String(repeating: "Story ", count: 100).write(to: source, atomically: true, encoding: .utf8)
        let library = guest(root)
        await library.add(source)
        let book = try XCTUnwrap(library.volume)
        library.record(book, resource: "text", position: 410, fraction: 0.7, progress: 0.7)
        let local = try XCTUnwrap(library.places[book.id])
        let macID = UUID()
        let back = ReaderLocator(publicationFingerprint: book.fingerprint, resourceID: "text",
                                 position: 52, progression: 0.09)
        let date = local.updatedAt.addingTimeInterval(1)
        let mac = ReaderCloudReadingState(fileID: macID, locator: back, progress: 0.09,
                                          lastOpenedAt: date, updatedAt: date)
        XCTAssertTrue(library.mergePositions([mac, local]))
        XCTAssertEqual(library.places[book.id]?.locator, back)
        XCTAssertEqual(library.resumeRevision, 1)
        XCTAssertFalse(library.mergePositions([mac, local]))
        XCTAssertEqual(library.resumeRevision, 1)
    }
}

extension LibraryTests {
    func testRoutineLearnsFromDifferentDaysInsteadOfPageTurns() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let morning = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 1, hour: 9)))
        var history = ReadingRoutine()
        for minute in 0..<40 {
            history.record(morning.addingTimeInterval(Double(minute * 60)), calendar: calendar)
        }
        XCTAssertEqual(history.visits.count, 1)
        let day = 86400.0
        let now = morning.addingTimeInterval(2 * day - 3600)
        XCTAssertEqual(history.next(after: now, lastRead: morning, calendar: calendar), now.addingTimeInterval(11 * 3600))
        history.record(morning.addingTimeInterval(day), calendar: calendar)
        XCTAssertEqual(history.next(after: now, lastRead: morning, calendar: calendar), now.addingTimeInterval(3600))
        XCTAssertEqual(history.next(after: now, lastRead: now, calendar: calendar), now.addingTimeInterval(day + 3600))
        history.record(now.addingTimeInterval(32 * day), calendar: calendar)
        XCTAssertEqual(history.visits.count, 1)
    }

    func testRoutineAvoidsOvernightAlerts() throws {
        let calendar = Calendar.current
        let night = calendar.startOfDay(for: Date())
        var history = ReadingRoutine()
        for day in 1...5 {
            history.record(try XCTUnwrap(calendar.date(byAdding: .day, value: -day, to: night)))
        }
        let next = try XCTUnwrap(history.next(after: night, lastRead: night))
        XCTAssertEqual(calendar.component(.hour, from: next), 19)
    }
}

extension LibraryTests {
    func testTimeZoneChangeRequiresDaylightAndAReadingBreak() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let noon = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 6, day: 1, hour: 12)))
        let routine = ReadingRoutine()
        let old = noon.addingTimeInterval(-4 * 3600)
        XCTAssertEqual(routine.afterTravel(now: noon, lastRead: old, previousZone: "Asia/Tokyo", calendar: calendar),
                       noon.addingTimeInterval(2700))
        XCTAssertNil(routine.afterTravel(now: noon, lastRead: noon, previousZone: "Asia/Tokyo", calendar: calendar))
        XCTAssertNil(routine.afterTravel(now: noon, lastRead: old, previousZone: calendar.timeZone.identifier, calendar: calendar))
        XCTAssertNil(routine.afterTravel(now: noon.addingTimeInterval(36000), lastRead: old, previousZone: "Asia/Tokyo", calendar: calendar))
    }

    func testRealScheduler() async throws {
        #if targetEnvironment(simulator)
        let status = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
        try XCTSkipUnless(status == .authorized, "Enable notifications on the test simulator first.")
        #else
        throw XCTSkip("Use a test simulator for notification scheduling.")
        #endif
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "Garden.txt")
        try String(repeating: "Garden ", count: 100).write(to: source, atomically: true, encoding: .utf8)
        let library = guest(root)
        await library.add(source)
        let book = try XCTUnwrap(library.volume)
        library.record(book, resource: "text", position: 40, fraction: 0.1, progress: 0.1)
        let reminders = ReadingReminders.shared
        let center = UNUserNotificationCenter.current()
        await reminders.configure(library, learn: true, travel: nil)
        let requests = await center.pendingNotificationRequests()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.content.body, "Continue Garden")
        XCTAssertEqual(requests.first?.content.userInfo["book"] as? String, book.id.uuidString)
        await reminders.configure(library, learn: true, travel: Date.now.addingTimeInterval(600))
        let trip = await center.pendingNotificationRequests()
        XCTAssertEqual(trip.count, 1)
        XCTAssertEqual(trip.first?.content.title, "Settled in?")
        await reminders.configure(library, learn: false, travel: nil)
        let empty = await center.pendingNotificationRequests()
        XCTAssertTrue(empty.isEmpty)
    }
}

extension LibraryTests {
    func testPersonalRemindersRespectSavedChoiceAndSystemDenial() {
        let start = ReadingReminders.shouldStartAutomatically
        XCTAssertTrue(start(nil, .notDetermined))
        XCTAssertTrue(start(nil, .provisional))
        XCTAssertTrue(start(nil, .authorized))
        XCTAssertFalse(start(nil, .denied))
        XCTAssertFalse(start(false, .authorized))
        XCTAssertFalse(start(true, .authorized))
    }
}

extension LibraryTests {
    func testDownloadedPapersAndRecentReopeningSurviveRestart() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = guest(root)
        for (name, text) in [("Article", "Abstract\nWe propose a new method.\nReferences"),
                             ("Novel", "Chapter One\nA short story.")] {
            let url = root.appending(path: name + ".pdf")
            let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 500, height: 700))
            try renderer.writePDF(to: url) { context in
                context.beginPage()
                (text as NSString).draw(in: CGRect(x: 20, y: 20, width: 460, height: 660),
                                        withAttributes: [.font: UIFont.systemFont(ofSize: 15)])
            }
            await library.add(url)
            let book = try XCTUnwrap(library.volume)
            library.record(book, resource: "page-0", position: 0, fraction: 0, progress: 0)
        }
        let article = try XCTUnwrap(library.files.first { $0.title == "Article" })
        for _ in 0..<100 where !library.isPaper(article) { try await Task.sleep(for: .milliseconds(15)) }
        XCTAssertEqual(library.files.filter { library.isPaper($0) }.map(\.title), ["Article"])
        let stamp = library.places[article.id]?.updatedAt
        XCTAssertEqual(library.recentFiles.first?.title, "Novel")
        await library.open(article)
        let restored = guest(root)
        XCTAssertEqual(restored.recentFiles.first?.id, article.id)
        XCTAssertEqual(restored.places[article.id]?.updatedAt, stamp)
        XCTAssertTrue(restored.isPaper(article))
    }

    func testRideNeedsAnActualStopAndAnHourOfTravel() throws {
        let now = try XCTUnwrap(Calendar.current.date(bySettingHour: 15, minute: 0, second: 0, of: .now))
        func ride(_ minutes: Int, stop: Int, driving: Bool = false) -> Bool {
            RoadTrip.arrived([
                TravelSample(time: now.addingTimeInterval(Double(-60 * (minutes + stop))), vehicle: true, stopped: false),
                TravelSample(time: now.addingTimeInterval(Double(-60 * stop)), vehicle: driving, stopped: true)
            ], now: now)
        }
        XCTAssertTrue(ride(75, stop: 12))
        XCTAssertFalse(ride(20, stop: 12))
        XCTAssertFalse(ride(90, stop: 2))
        XCTAssertFalse(ride(90, stop: 12, driving: true))
        XCTAssertFalse(ride(90, stop: 90))
    }
}

extension LibraryTests {
    func testInTransitNeedsSustainedMovementAndRespectsQuietHours() throws {
        let noon = try XCTUnwrap(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: .now))
        func sample(_ minutes: Int, _ moving: Bool) -> TravelSample {
            TravelSample(time: noon.addingTimeInterval(-Double(minutes * 60)), vehicle: moving, stopped: !moving)
        }
        XCTAssertTrue(RoadTrip.inTransit([sample(35, true)], now: noon))
        XCTAssertTrue(RoadTrip.inTransit([sample(36, true), sample(12, false), sample(10, true)], now: noon))
        XCTAssertFalse(RoadTrip.inTransit([sample(29, true)], now: noon))
        XCTAssertFalse(RoadTrip.inTransit([sample(40, true), sample(12, false), sample(2, true)], now: noon))
        XCTAssertFalse(RoadTrip.inTransit([sample(40, true), sample(1, false)], now: noon))
        XCTAssertFalse(RoadTrip.inTransit([sample(40, true)], now: noon.addingTimeInterval(11 * 3600)))
    }
}

extension LibraryTests {
    func testPaperLinkIsCopiedOnceAndAvailableOffline() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = root.appending(path: "response")
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 400, height: 600))
        try renderer.writePDF(to: raw) { context in
            context.beginPage()
            ("Abstract\nWe present an example paper." as NSString).draw(at: .zero, withAttributes: nil)
        }
        let link = try PaperLink("https://arxiv.org/abs/2606.11893v1")
        let staged = try link.stage(raw)
        XCTAssertEqual(staged.pathExtension, "pdf")
        let library = guest(root)
        await library.add(staged)
        await library.add(staged)
        XCTAssertEqual(library.files.count, 1)
        try FileManager.default.removeItem(at: staged.deletingLastPathComponent())
        let restored = guest(root)
        let file = try XCTUnwrap(restored.files.first)
        await restored.open(file)
        XCTAssertEqual(restored.volume?.id, file.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored.url(file).path))
    }
}

extension LibraryTests {
    func testRemotePaperUsesOriginalFilenameBeforeOpening() {
        let library = guest(URL.temporaryDirectory.appending(path: UUID().uuidString))
        let file = ReaderLibraryFile(id: UUID(), folderID: nil, displayName: "A paper",
            originalFilename: "2606.11893v1.pdf", mediaType: "application/pdf", byteSize: 1234,
            sha256: nil, status: "ready")
        XCTAssertFalse(FileManager.default.fileExists(atPath: library.url(file).path))
        XCTAssertTrue(library.isPaper(file))
    }
}
