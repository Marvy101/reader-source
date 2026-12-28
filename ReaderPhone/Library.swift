import SwiftUI
import PDFKit

extension ReaderLibraryFile {
    var format: PublicationFormat? {
        switch mediaType {
        case "application/pdf": .pdf
        case "application/epub+zip": .epub
        case "text/plain": .plainText
        default: try? PublicationFormat.detect(for: URL(filePath: originalFilename))
        }
    }

    var pdf: Bool { format == .pdf }
    var suffix: String { format == .plainText ? ".txt" : pdf ? ".pdf" : ".epub" }
    var title: String {
        let name = displayName as NSString
        return ["epub", "pdf", "txt", "text"].contains(name.pathExtension.lowercased()) ? name.deletingPathExtension : displayName
    }
}

struct Volume: Identifiable {
    let file: ReaderLibraryFile
    let url: URL
    let fingerprint: String
    let epub: EPUBPublication?
    let text: PlainTextPublication?
    var id: UUID { file.id }
}

@MainActor @Observable
final class Library {
    let account: ReaderAccountModel
    private let root: URL
    var session: ReaderAuthSession? { account.session }
    private let papers = PaperIndex()

    var recentFiles: [ReaderLibraryFile] {
        files.recentFirst(places.mapValues(\.lastOpenedAt))
    }

    func isPaper(_ file: ReaderLibraryFile) -> Bool {
        file.pdf && papers.contains(file.sha256 ?? file.id.uuidString, name: file.originalFilename)
    }

    private func inspectPaper(_ file: ReaderLibraryFile) {
        guard file.pdf else { return }
        papers.inspect(url(file), key: file.sha256 ?? file.id.uuidString)
    }

    private(set) var files: [ReaderLibraryFile] = []
    private(set) var places: [UUID: ReaderCloudReadingState] = [:]
    private(set) var notebook = Notebook()
    var destination: ReaderLocator?
    private var pending: Set<UUID> = []
    private var uploads: Set<UUID> = []
    private var refreshRequested = false
    private var uploadRequested = false
    private var debounce: Task<Void, Never>?
    var busy = false
    private(set) var syncing = false
    var error: String?
    var volume: Volume?
    private(set) var resumeRevision = 0
    var synced: Date?
    private var directory: URL {
        root.appending(path: session?.user.id ?? "guest", directoryHint: .isDirectory)
    }
    private struct Snapshot: Codable {
        let files: [ReaderLibraryFile]
        let places: [UUID: ReaderCloudReadingState]
        let uploads: Set<UUID>?
        let pending: Set<UUID>
    }

    init(
        root: URL = .applicationSupportDirectory,
        account: ReaderAccountModel = ReaderAccountModel(
            backend: ReaderBackendClient.live(), credentialStore: KeychainReaderCredentialStore()
        )
    ) {
        self.root = root
        self.account = account
        restore()
    }

    private func restore() {
        let data = try? Data(contentsOf: directory.appending(path: "library.json"))
        let snapshot = data.flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        let notes = try? Data(contentsOf: directory.appending(path: "notebook.json"))
        notebook = notes.flatMap { try? JSONDecoder().decode(Notebook.self, from: $0) } ?? Notebook()
        if session != nil {
            for thread in notebook.chats {
                account.chats.record(thread.id, thread.snapshot, updated: thread.updated)
            }
        }
        files = snapshot?.files ?? []
        places = snapshot?.places ?? [:]
        files.forEach { inspectPaper($0) }
        uploads = snapshot?.uploads ?? []
        pending = snapshot?.pending ?? []
        synced = nil
    }

    private func save() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let snapshot = Snapshot(files: files, places: places, uploads: uploads, pending: pending)
        try JSONEncoder().encode(snapshot).write(to: directory.appending(path: "library.json"), options: .atomic)
    }

    func signIn(_ email: String, _ password: String) async {
        guard !busy else { return }
        busy = true
        await account.signIn(email: email, password: password)
        error = account.errorMessage
        restore()
        busy = false
        await sync()
    }

    func signOut() {
        guard !busy, !syncing else { return }
        account.signOut()
        debounce?.cancel()
        error = nil
        restore()
    }

    // Pull only checkpoints during a reading session. Library and annotation
    // refreshes can take longer, especially when importing a new book.
    func refreshPositions() async {
        guard session != nil, !busy else { return }
        guard !syncing else {
            if !pending.isEmpty { refreshRequested = true }
            return
        }
        syncing = true
        defer { finishSync() }
        do { try await exchangePositions() }
        catch { /* Keep pending edits on disk for the next foreground tick. */ }
    }

    private func finishSync() {
        syncing = false
        if uploadRequested {
            uploadRequested = false
            Task { await sync() }
        } else if refreshRequested {
            refreshRequested = false
            Task { await refreshPositions() }
        }
    }

    private func exchangePositions() async throws {
        let changes = pending.subtracting(uploads).compactMap { places[$0] }
        let owner = session?.user.id
        let remote = try await account.syncReadingStates(changes)
        guard owner == session?.user.id else { throw CancellationError() }
        var changed = false
        for sent in changes where places[sent.fileID] == sent {
            pending.remove(sent.fileID)
            changed = true
        }
        if mergePositions(remote) { changed = true }
        if changed { try save() }
    }

    @discardableResult
    func mergePositions(_ remote: [ReaderCloudReadingState]) -> Bool {
        var changed = false
        // A Mac import and a phone import can share a digest but have different file IDs.
        let editions = files.reduce(into: [String: UUID]()) { result, file in
            if let digest = file.sha256, !digest.isEmpty { result[digest] = file.id }
        }
        for item in remote {
            let digest = item.locator.publicationFingerprint
            let id = volume?.fingerprint == digest ? volume?.id : editions[digest]
            let targets = Set([item.fileID, id ?? item.fileID])
            for target in targets where item.updatedAt > (places[target]?.updatedAt ?? .distantPast) {
                if volume?.id == target && places[target]?.locator != item.locator { resumeRevision += 1 }
                places[target] = ReaderCloudReadingState(fileID: target, locator: item.locator,
                    progress: item.progress, lastOpenedAt: item.lastOpenedAt, updatedAt: item.updatedAt)
                pending.remove(target)
                changed = true
            }
        }
        return changed
    }

    func sync() async {
        guard session != nil, !busy, !syncing else { return }
        syncing = true
        defer { finishSync() }
        do {
            let queued = files.filter { uploads.contains($0.id) }
            for file in queued {
                guard let format = file.format, let digest = file.sha256 else { continue }
                let reference = PublicationReference(sourceURL: url(file), format: format,
                                                     fingerprint: digest, coverURL: nil)
                let book = Book(id: file.id, title: file.title, author: "", progress: 0, coverStyle: .forest,
                                formatLabel: format.displayName, readingLength: .reflowable,
                                sample: ReadingSample(chapter: "", section: "", paragraphs: []), publication: reference)
                try await account.syncOriginalFile(for: book)
            }
            let organization = try await account.libraryOrganization()
            let available = organization.files.filter { $0.status == "ready" && $0.format != nil }
            for local in queued {
                guard let remote = available.first(where: { $0.sha256 == local.sha256 }) else { continue }
                uploads.remove(local.id)
                if local.id != remote.id {
                    if let state = places.removeValue(forKey: local.id) {
                        places[remote.id] = ReaderCloudReadingState(fileID: remote.id, locator: state.locator,
                            progress: state.progress, lastOpenedAt: state.lastOpenedAt, updatedAt: state.updatedAt)
                        pending.remove(local.id)
                        pending.insert(remote.id)
                    }
                    if let current = volume, current.id == local.id {
                        volume = Volume(file: remote, url: current.url, fingerprint: current.fingerprint,
                                        epub: current.epub, text: current.text)
                    }
                }
            }
            files = (files.filter { uploads.contains($0.id) } + available).uniqueEditions(places: places)
            try save()
            try await exchangePositions()
            files = (files.filter { uploads.contains($0.id) } + available).uniqueEditions(places: places)
            try save()
            files.forEach { inspectPaper($0) }
            let changes = notebook.highlights.filter { notebook.dirty.contains($0.id) }
            let incoming = try await account.syncAnnotations(changes)
            notebook.merge(incoming, acknowledging: changes)
            saveNotebook()
            synced = .now
            error = nil
        } catch {
            if session == nil {
                volume = nil
                restore()
            }
            self.error = "Sync paused. " + error.localizedDescription
        }
    }

    func url(_ file: ReaderLibraryFile) -> URL {
        let previous = directory.appending(path: file.id.uuidString + file.suffix)
        if FileManager.default.fileExists(atPath: previous.path) { return previous }
        if let hash = file.sha256, hash.count == 64, hash.allSatisfy(\.isHexDigit) {
            return directory.appending(path: hash + file.suffix)
        }
        return previous
    }

    func open(_ file: ReaderLibraryFile, at locator: ReaderLocator? = nil) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let destination = url(file)
        do {
            if !FileManager.default.fileExists(atPath: destination.path) {
                let source = try await account.downloadLibraryFile(file.id)
                defer { try? FileManager.default.removeItem(at: source) }
                let digest = try await Task.detached { try FileFingerprint.sha256(of: source) }.value
                guard file.sha256 == nil || file.sha256 == digest else { throw ReaderBackendError.invalidResponse }
                try FileManager.default.moveItem(at: source, to: destination)
            }
            inspectPaper(file)
            self.destination = locator
            volume = try await Task.detached {
                let epub = file.format == .epub ? try EPUBPublicationLoader.load(from: destination) : nil
                let text = file.format == .plainText ? try PlainTextPublication.load(from: destination) : nil
                let digest = try epub?.fingerprint ?? file.sha256 ?? FileFingerprint.sha256(of: destination)
                return Volume(file: file, url: destination, fingerprint: digest, epub: epub, text: text)
            }.value
            if let state = places[file.id] {
                places[file.id] = ReaderCloudReadingState(fileID: file.id, locator: state.locator,
                    progress: state.progress, lastOpenedAt: .now, updatedAt: state.updatedAt)
                try save()
            }
        } catch { self.error = error.localizedDescription }
    }

    func record(_ book: Volume, resource: String, position: Int, fraction: Double, progress: Double) {
        guard volume?.id == book.id else { return }
        let locator = ReaderLocator(publicationFingerprint: book.fingerprint, resourceID: resource,
                                    position: position, progression: fraction)
        ReadingReminders.shared.record()
        places[book.id] = ReaderCloudReadingState(fileID: book.id, locator: locator, progress: progress, lastOpenedAt: .now, updatedAt: .now)
        if session != nil { pending.insert(book.id) }
        do { try save() } catch { self.error = error.localizedDescription }
        debounce?.cancel()
        debounce = Task {
            try? await Task.sleep(for: .milliseconds(600))
            if !Task.isCancelled { await refreshPositions() }
        }
    }
}

extension Library {
    func add(_ source: URL) async {
        guard !busy else { return }
        busy = true
        error = nil
        let granted = source.startAccessingSecurityScopedResource()
        defer {
            if granted { source.stopAccessingSecurityScopedResource() }
            busy = false
        }
        do {
            let format = try PublicationFormat.detect(for: source)
            let mediaType = switch format {
            case .pdf: "application/pdf"
            case .epub: "application/epub+zip"
            case .plainText: "text/plain"
            }
            let digest = try await Task.detached { try FileFingerprint.sha256(of: source) }.value
            if let existing = files.first(where: { $0.sha256 == digest }) {
                busy = false
                await open(existing)
                return
            }
            try await Task.detached {
                switch format {
                case .pdf:
                    guard let pdf = PDFDocument(url: source), pdf.pageCount > 0, !pdf.isLocked else {
                        throw PublicationImportError.unreadablePDF
                    }
                case .epub:
                    _ = try EPUBPublicationLoader.load(from: source)
                case .plainText:
                    guard PlainTextPublication.decode(url: source) != nil else {
                        throw PublicationImportError.unreadableText
                    }
                }
            }.value
            let file = ReaderLibraryFile(id: UUID(), folderID: nil, displayName: source.lastPathComponent,
                                         originalFilename: source.lastPathComponent,
                                         mediaType: mediaType,
                                         byteSize: Int64(try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0),
                                         sha256: digest, status: "ready")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = url(file)
            if !FileManager.default.fileExists(atPath: destination.path) {
                try await Task.detached { try FileManager.default.copyItem(at: source, to: destination) }.value
            }
            files.insert(file, at: 0)
            if session != nil { uploads.insert(file.id) }
            try save()
            busy = false
            await open(file)
            if session != nil {
                if syncing { uploadRequested = true }
                else { Task { await sync() } }
            }
        } catch { self.error = error.localizedDescription }
    }
}

struct PhoneThread: Identifiable, Codable {
    let id: UUID
    let updated: Date
    let snapshot: ReaderAssistantSessionSnapshot
}

struct Notebook: Codable {
    var highlights: [ReaderAnnotation] = []
    var dirty: Set<UUID> = []
    var chats: [PhoneThread] = []

    mutating func merge(_ incoming: [ReaderAnnotation], acknowledging sent: [ReaderAnnotation]) {
        var byID = Dictionary(highlights.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.updatedAt > b.updatedAt ? a : b })
        for item in sent where byID[item.id] == item { dirty.remove(item.id) }
        for mark in incoming where mark.updatedAt > (byID[mark.id]?.updatedAt ?? .distantPast) {
            byID[mark.id] = mark
            dirty.remove(mark.id)
        }
        highlights = byID.values.sorted { $0.updatedAt > $1.updatedAt }
    }
}

extension Library {
    private func saveNotebook() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(notebook).write(to: directory.appending(path: "notebook.json"), options: .atomic)
        } catch { self.error = error.localizedDescription }
    }

    func keep(_ mark: ReaderAnnotation) {
        notebook.highlights.removeAll { $0.id == mark.id }
        notebook.highlights.insert(mark, at: 0)
        if session != nil { notebook.dirty.insert(mark.id) }
        saveNotebook()
        Task { await sync() }
    }

    var threads: [PhoneThread] {
        guard session != nil else { return notebook.chats }
        var result = account.chats.threads.map { PhoneThread(id: $0.id, updated: $0.updated, snapshot: $0.snapshot) }
        for local in notebook.chats where !local.snapshot.draftQuestion.isEmpty || local.snapshot.pendingAttachments?.isEmpty == false {
            if let index = result.firstIndex(where: { $0.id == local.id }) {
                let shared = result[index].snapshot
                let draft = ReaderAssistantSessionSnapshot(source: shared.source,
                    draftQuestion: local.snapshot.draftQuestion, messages: shared.messages,
                    isPassageAttached: local.snapshot.isPassageAttached, pendingAttachments: local.snapshot.pendingAttachments,
                    generatedTitle: shared.generatedTitle, contextScope: local.snapshot.contextScope)
                result[index] = PhoneThread(id: local.id, updated: max(result[index].updated, local.updated), snapshot: draft)
            } else { result.append(local) }
        }
        return result.sorted { $0.updated > $1.updated }
    }

    var localChats: [PhoneThread] {
        guard session != nil,
              let data = try? Data(contentsOf: root.appending(path: "guest/notebook.json")),
              let local = try? JSONDecoder().decode(Notebook.self, from: data) else { return [] }
        let existing = Set(threads.map(\.id))
        return local.chats.filter { !existing.contains($0.id) }
    }

    func copyLocalChats() {
        for thread in localChats {
            account.chats.record(thread.id, thread.snapshot, updated: thread.updated)
        }
        Task { await account.chats.sync(using: account) }
    }

    func storeChat(_ id: UUID, snapshot: ReaderAssistantSessionSnapshot, owner: String?) {
        guard owner == session?.user.id else { return }
        if owner != nil { account.chats.record(id, snapshot) }
        notebook.chats.removeAll { $0.id == id }
        if !snapshot.messages.isEmpty || !snapshot.draftQuestion.isEmpty {
            notebook.chats.insert(PhoneThread(id: id, updated: .now, snapshot: snapshot), at: 0)
        }
        saveNotebook()
    }
}
